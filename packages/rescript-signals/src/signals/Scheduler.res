// Current execution context for computeds (subs IS the observer)
let currentComputedSubs: ref<option<Core.subs>> = ref(None)

// Current execution context for effects
let currentObserver: ref<option<Core.observer>> = ref(None)

// Current dependency tracking version (shared across nested compute/effect runs)
let currentTrackingVersion: ref<int> = ref(0)

// Per-run dependency cursors (separate from true tail pointers).
let currentComputedDepCursor: ref<option<Core.link>> = ref(None)
let currentObserverDepCursor: ref<option<Core.link>> = ref(None)

// Pending effects to execute
let pendingEffects: array<Core.observer> = []
// Pending computeds to recompute (subs that are dirty)
let pendingComputedSubs: array<Core.subs> = []
let flushing: ref<bool> = ref(false)
let pendingEffectsNeedsSort: ref<bool> = ref(false)
let pendingComputedNeedsSort: ref<bool> = ref(false)
let lastEnqueuedEffectLevel: ref<int> = ref(0)
let lastEnqueuedComputedLevel: ref<int> = ref(0)

// How many reads so far found their node loading. A run compares it before
// and after to learn whether it read anything unsettled; `Async.isPending`
// does the same around the function it is given.
let loadingReads: ref<int> = ref(0)

// After the value is read: count a loading node, and throw what an errored
// one holds. Only reached when the node carries a status bit.
let readStatus = (subs: Core.subs): unit => {
  if Int.bitwiseAnd(subs.flags, Core.flag_loading) !== 0 {
    loadingReads := loadingReads.contents + 1
  }
  if Core.isErrored(subs) {
    Core.throwValue(subs.error)
  }
}

// Queue for iterative dirty marking
let dirtyQueue: array<Core.subs> = []

// Efficient array clear
let clearArray: array<'a> => unit = %raw(`function(arr) { arr.length = 0 }`)
let drainProcessedPrefix: (array<'a>, int) => unit = %raw(`
function(arr, processedCount) {
  if (processedCount <= 0) return;
  if (processedCount >= arr.length) {
    arr.length = 0;
    return;
  }
  arr.copyWithin(0, processedCount);
  arr.length = arr.length - processedCount;
}
`)

// Add effect to pending if not already there
let addEffectToPending = (observer: Core.observer): unit => {
  if !Core.isPending(observer) {
    Core.setPending(observer)
    let lengthBefore = pendingEffects->Array.length
    if lengthBefore == 0 {
      pendingEffectsNeedsSort := false
    } else if observer.level < lastEnqueuedEffectLevel.contents {
      pendingEffectsNeedsSort := true
    }
    pendingEffects->Array.push(observer)->ignore
    lastEnqueuedEffectLevel := observer.level
  }
}

// Add computed to pending if not already there
let addComputedToPending = (subs: Core.subs): unit => {
  if !Core.isSubsPending(subs) {
    Core.setSubsPending(subs)
    let lengthBefore = pendingComputedSubs->Array.length
    if lengthBefore == 0 {
      pendingComputedNeedsSort := false
    } else if subs.level < lastEnqueuedComputedLevel.contents {
      pendingComputedNeedsSort := true
    }
    pendingComputedSubs->Array.push(subs)->ignore
    lastEnqueuedComputedLevel := subs.level
  }
}

// Track a dependency from a computed (subs tracks subs)
let trackDepFromComputed = (computedSubs: Core.subs, sourceSubs: Core.subs): unit => {
  let computedObserver: Core.observer = Obj.magic(computedSubs)
  // Dependency reuse below stays cheap: lastSourceVersion is not maintained on
  // it. Only a detached computed reads it, and ensureComputedFresh stamps the
  // whole chain right after a detached recompute. An attached computed that
  // may be stale learns whether a source moved another way (`checkSources`).

  if computedSubs.firstDep === None {
    let newLink: Core.link = Core.makeLink(sourceSubs, computedObserver)
    newLink.lastTrackedVersion = currentTrackingVersion.contents
    newLink.lastSourceVersion = sourceSubs.version
    Core.linkToSubsDeps(computedSubs, newLink)
    // A detached computed records what it depends on but does not attach to it.
    if !Core.isDetached(computedSubs) {
      Core.linkToSubs(sourceSubs, newLink)
    }
    if Debug.enabled.contents {
      Debug.linked(Obj.magic(sourceSubs), Obj.magic(computedSubs))
    }
    currentComputedDepCursor := Some(newLink)
  } else {
    let currentVersion = currentTrackingVersion.contents
    // Fast path: reuse run cursor or cursor.next to avoid scanning in common cases.
    let fastPathFound = ref(false)
    switch currentComputedDepCursor.contents {
    | Some(cursor) =>
      if cursor.subs === sourceSubs && cursor.observer === computedObserver {
        cursor.lastTrackedVersion = currentVersion
        fastPathFound.contents = true
      } else {
        switch cursor.nextDep {
        | Some(nextDep) =>
          if nextDep.subs === sourceSubs && nextDep.observer === computedObserver {
            nextDep.lastTrackedVersion = currentVersion
            currentComputedDepCursor := Some(nextDep)
            fastPathFound.contents = true
          }
        | None => ()
        }
      }
    | None => ()
    }

    if !fastPathFound.contents {
      switch sourceSubs.last {
      | Some(lastSubLink) =>
        if lastSubLink.lastTrackedVersion === currentVersion && lastSubLink.observer === computedObserver {
          lastSubLink.lastTrackedVersion = currentVersion
          currentComputedDepCursor := Some(lastSubLink)
          fastPathFound.contents = true
        }
      | None => ()
      }
    }

    if !fastPathFound.contents {
      // Fall back to full scan
      let found = ref(false)
      let foundLink: ref<option<Core.link>> = ref(None)
      let link = ref(computedSubs.firstDep)
      while link.contents !== None && !found.contents {
        switch link.contents {
        | Some(l) =>
          if l.subs === sourceSubs {
            l.lastTrackedVersion = currentVersion
            foundLink := Some(l)
            found := true
          } else {
            link := l.nextDep
          }
        | None => ()
        }
      }

      // Create new link only if not found
      if !found.contents {
        let newLink: Core.link = Core.makeLink(sourceSubs, computedObserver)
        newLink.lastTrackedVersion = currentVersion
        newLink.lastSourceVersion = sourceSubs.version
        Core.linkToSubsDeps(computedSubs, newLink)
        if !Core.isDetached(computedSubs) {
          Core.linkToSubs(sourceSubs, newLink)
        }
        if Debug.enabled.contents {
          Debug.linked(Obj.magic(sourceSubs), Obj.magic(computedSubs))
        }
        currentComputedDepCursor := Some(newLink)
      } else {
        currentComputedDepCursor := foundLink.contents
      }
    }
  }
}

// Track a dependency from an effect (observer tracks subs)
// Uses version-based duplicate detection within a run cycle
let trackDepFromEffect = (observer: Core.observer, sourceSubs: Core.subs): unit => {
  if observer.firstDep === None {
    let newLink: Core.link = Core.makeLink(sourceSubs, observer)
    newLink.lastTrackedVersion = currentTrackingVersion.contents
    Core.linkToDeps(observer, newLink)
    Core.linkToSubs(sourceSubs, newLink)
    if Debug.enabled.contents {
      Debug.linked(Obj.magic(sourceSubs), Obj.magic(observer))
    }
    currentObserverDepCursor := Some(newLink)
  } else {
    let currentVersion = currentTrackingVersion.contents
    // Fast path: reuse run cursor or cursor.next to avoid scanning in common cases.
    let fastPathFound = ref(false)
    switch currentObserverDepCursor.contents {
    | Some(cursor) =>
      if cursor.subs === sourceSubs && cursor.observer === observer {
        cursor.lastTrackedVersion = currentVersion
        fastPathFound.contents = true
      } else {
        switch cursor.nextDep {
        | Some(nextDep) =>
          if nextDep.subs === sourceSubs && nextDep.observer === observer {
            nextDep.lastTrackedVersion = currentVersion
            currentObserverDepCursor := Some(nextDep)
            fastPathFound.contents = true
          }
        | None => ()
        }
      }
    | None => ()
    }

    if !fastPathFound.contents {
      switch sourceSubs.last {
      | Some(lastSubLink) =>
        if lastSubLink.lastTrackedVersion === currentVersion && lastSubLink.observer === observer {
          lastSubLink.lastTrackedVersion = currentVersion
          currentObserverDepCursor := Some(lastSubLink)
          fastPathFound.contents = true
        }
      | None => ()
      }
    }

    if !fastPathFound.contents {
      let found = ref(false)
      let foundLink: ref<option<Core.link>> = ref(None)
      let link = ref(observer.firstDep)
      while link.contents !== None && !found.contents {
        switch link.contents {
        | Some(l) =>
          if l.subs === sourceSubs {
            l.lastTrackedVersion = currentVersion
            foundLink := Some(l)
            found := true
          } else {
            link := l.nextDep
          }
        | None => ()
        }
      }

      // Create new link only if not found
      if !found.contents {
        let newLink: Core.link = Core.makeLink(sourceSubs, observer)
        newLink.lastTrackedVersion = currentVersion
        Core.linkToDeps(observer, newLink)
        Core.linkToSubs(sourceSubs, newLink)
        if Debug.enabled.contents {
          Debug.linked(Obj.magic(sourceSubs), Obj.magic(observer))
        }
        currentObserverDepCursor := Some(newLink)
      } else {
        currentObserverDepCursor := foundLink.contents
      }
    }
  }
}

// Track dependency - routes to appropriate function based on current context
let trackDep = (subs: Core.subs): unit => {
  switch currentComputedSubs.contents {
  | Some(computedSubs) => trackDepFromComputed(computedSubs, subs)
  | None =>
    switch currentObserver.contents {
    | Some(observer) => trackDepFromEffect(observer, subs)
    | None => ()
    }
  }
}

// Compare by level for sorting
let compareEffectsByLevel = (a: Core.observer, b: Core.observer): float => {
  Int.toFloat(a.level - b.level)
}

let compareSubsByLevel = (a: Core.subs, b: Core.subs): float => {
  Int.toFloat(a.level - b.level)
}

// Compute level for a computed (based on its dependencies)
let computeSubsLevel = (s: Core.subs): int => {
  let maxLevel = ref(0)
  let link = ref(s.firstDep)
  while link.contents !== None {
    switch link.contents {
    | Some(l) =>
      // Check if the source is a computed
      if Core.isComputed(l.subs) {
        if l.subs.level > maxLevel.contents {
          maxLevel := l.subs.level
        }
      }
      link := l.nextDep
    | None => ()
    }
  }
  maxLevel.contents + 1
}

// Compute level for an effect
let computeLevel = (observer: Core.observer): int => {
  let maxLevel = ref(0)
  let link = ref(observer.firstDep)
  while link.contents !== None {
    switch link.contents {
    | Some(l) =>
      if Core.isComputed(l.subs) {
        if l.subs.level > maxLevel.contents {
          maxLevel := l.subs.level
        }
      }
      link := l.nextDep
    | None => ()
    }
  }
  maxLevel.contents + 1
}

// Run one computed recompute cycle with link reuse.
let runComputedCycle = (subs: Core.subs, ~clearPending: bool): unit => {
  let previousTrackingVersion = currentTrackingVersion.contents
  let previousVersion = subs.version

  // Increment tracking version for this cycle
  Core.trackingVersion := Core.trackingVersion.contents + 1
  currentTrackingVersion.contents = Core.trackingVersion.contents

  // DON'T clear deps - we'll reuse existing links
  if clearPending {
    Core.clearSubsPending(subs)
  }

  let prev = currentComputedSubs.contents
  let prevCursor = currentComputedDepCursor.contents
  currentComputedSubs := Some(subs)
  currentComputedDepCursor := subs.firstDep
  let debug = Debug.enabled.contents
  if debug {
    Debug.runStart(Obj.magic(subs))
  }

  try {
    let loadingBefore = loadingReads.contents
    switch subs.compute {
    | Some(compute) => {
        let cell: Core.cell<Obj.t> = Obj.magic(subs.cell)
        switch compute() {
        | next =>
          let hadError = Core.isErrored(subs)
          if hadError {
            Core.clearFlag(subs, Core.flag_errored)
            subs.error = Core.noCell
          }
          // The first run, and a recovery from a failure, always count as a
          // change; otherwise a custom equals decides whether anything
          // downstream hears about it.
          let changed =
            !subs.deferEffectsUntilRecompute ||
            previousVersion == 0 ||
            hadError ||
            try {
              !cell.equals(cell.value, next)
            } catch {
            | _ => true
            }
          if changed {
            cell.value = next
            subs.version = subs.version + 1
          }
        | exception exn =>
          // A failure is a result like any other: held, thrown again by every
          // read, and replaced by the next run, which only a change to what
          // this run read before failing can cause.
          Core.setFlag(subs, Core.flag_errored)
          subs.error = Core.thrownValue(exn)
          subs.version = subs.version + 1
        }
      }
    | None => ()
    }
    if loadingReads.contents > loadingBefore {
      Core.setFlag(subs, Core.flag_deps_loading)
    } else if Int.bitwiseAnd(subs.flags, Core.flag_deps_loading) !== 0 {
      Core.clearFlag(subs, Core.flag_deps_loading)
    }

    // After compute: unlink stale deps (version != current)
    let link = ref(subs.firstDep)
    while link.contents !== None {
      switch link.contents {
      | Some(l) =>
        let next = l.nextDep
        if l.lastTrackedVersion !== currentTrackingVersion.contents {
          // Stale - unlink from source's subscriber list and our dep list
          Core.unlinkFromSubs(l)
          Core.unlinkFromSubsDeps(subs, l)
          if Debug.enabled.contents {
            Debug.unlinked(Obj.magic(l.subs), Obj.magic(subs))
          }
        }
        link := next
      | None => ()
      }
    }

    Core.clearSubsDirty(subs)
    Core.clearFlag(subs, Core.flag_check)
    subs.lastGlobalVersion = Core.globalVersion.contents
    if debug {
      Debug.runEnd(Obj.magic(subs), ~changed=subs.version !== previousVersion, ~threw=Core.isErrored(subs))
    }

    // Propagate only when computed output changed.
    if subs.first !== None && subs.version !== previousVersion {
      let subLink = ref(subs.first)
      while subLink.contents !== None {
        switch subLink.contents {
        | Some(l) =>
          let linkedSubs = (Obj.magic(l.observer): Core.subs)
          if Core.isComputed(linkedSubs) {
            // Mark downstream computed dirty (lazy propagation). This one did
            // change, so they are stale for certain, not maybe.
            Core.setSubsDirty(linkedSubs)
            Core.clearFlag(linkedSubs, Core.flag_check)
          } else {
            // Effects get queued for execution unless this effect is already running.
            switch currentObserver.contents {
            | Some(currentObserver) =>
              if currentObserver !== l.observer {
                addEffectToPending(l.observer)
              }
            | None => addEffectToPending(l.observer)
            }
          }
          subLink := l.nextSub
        | None => ()
        }
      }
    }

    currentComputedSubs := prev
    currentComputedDepCursor := prevCursor
    currentTrackingVersion.contents = previousTrackingVersion
  } catch {
  | exn =>
    currentComputedSubs := prev
    currentComputedDepCursor := prevCursor
    currentTrackingVersion.contents = previousTrackingVersion
    if debug {
      Debug.runEnd(Obj.magic(subs), ~changed=false, ~threw=true)
    }
    throw(exn)
  }
}

let recomputeAndLevel = (subs: Core.subs): unit => {
  let oldLevel = subs.level
  runComputedCycle(subs, ~clearPending=false)

  if oldLevel == 0 {
    subs.level = computeSubsLevel(subs)
  }
}

// Record where every source stands right now. A detached computed receives no
// notifications, so these stamps are the only thing that later tells it whether
// anything actually moved.
let stampSources = (s: Core.subs): unit => {
  let link = ref(s.firstDep)
  while link.contents !== None {
    switch link.contents {
    | Some(l) =>
      l.lastSourceVersion = l.subs.version
      link := l.nextDep
    | None => ()
    }
  }
}

// Ensure a computed signal is fresh before reading (with link reuse).
// Plain signals and settled computeds carry no flags in the mask, so the common
// read costs a single test - the same as before computeds could detach.
let rec ensureComputedFresh = (subs: Core.subs): unit => {
  if Int.bitwiseAnd(subs.flags, Core.flag_needs_settle) !== 0 && Core.isComputed(subs) {
    let detached = Core.isDetached(subs)
    if Core.isSubsDirty(subs) {
      // An attached computed hears about every write, so a set dirty flag is
      // authoritative. A detached one is told this way too, when it was marked
      // before detaching or has never been computed.
      if !detached && subs.lastGlobalVersion === Core.globalVersion.contents {
        // Dirty without a newer global write means stale dirty flag only.
        Core.clearSubsDirty(subs)
        Core.clearFlag(subs, Core.flag_check)
      } else if (
        !detached && Int.bitwiseAnd(subs.flags, Core.flag_check) !== 0 && !checkSources(subs)
      ) {
        // Reached through a computed that came out the same: nothing it read
        // moved, so the cached result stands.
        Core.clearSubsDirty(subs)
        Core.clearFlag(subs, Core.flag_check)
        subs.lastGlobalVersion = Core.globalVersion.contents
      } else {
        recomputeAndLevel(subs)
        if detached {
          stampSources(subs)
        }
      }
    } else if subs.lastGlobalVersion !== Core.globalVersion.contents {
      // Detached (the mask left nothing else it could be), so being un-dirty
      // proves nothing. No write anywhere since the last compute is the cheap
      // way out; otherwise compare each source against its recorded version.
      if sourcesChanged(subs) {
        recomputeAndLevel(subs)
        stampSources(subs)
      } else {
        // Verified fresh - re-stamp so the next read takes the cheap path.
        subs.lastGlobalVersion = Core.globalVersion.contents
      }
    }
  }
}

// Whether any source of a cold computed has moved since it was last read.
// A source that is itself a cold computed has to be settled first.
// Whether anything an attached, maybe-stale computed reads has changed. Each
// source is brought up to date in turn; a source whose recompute comes out
// changed marks its dependents plainly dirty (`runComputedCycle`), which
// clears this one's check flag. So the flag surviving every source means
// nothing moved, and the cached result stands. No versions are compared,
// so reads need not record any.
and checkSources = (s: Core.subs): bool => {
  let link = ref(s.firstDep)
  while link.contents !== None && Int.bitwiseAnd(s.flags, Core.flag_check) !== 0 {
    switch link.contents {
    | Some(l) =>
      ensureComputedFresh(l.subs)
      link := l.nextDep
    | None => ()
    }
  }
  Int.bitwiseAnd(s.flags, Core.flag_check) === 0
}

and sourcesChanged = (s: Core.subs): bool => {
  let changed = ref(false)
  let link = ref(s.firstDep)
  while link.contents !== None && !changed.contents {
    switch link.contents {
    | Some(l) =>
      ensureComputedFresh(l.subs)
      if l.subs.version !== l.lastSourceVersion {
        changed := true
      } else {
        link := l.nextDep
      }
    | None => ()
    }
  }
  changed.contents
}

// Retrack a computed (recompute with link reuse)
let retrackComputed = (s: Core.subs): unit => {
  let oldLevel = s.level
  if (
    !Core.isDetached(s) && Int.bitwiseAnd(s.flags, Core.flag_check) !== 0 && !checkSources(s)
  ) {
    // Queued only to see whether it changes, and nothing it read did.
    Core.clearSubsPending(s)
    Core.clearSubsDirty(s)
    Core.clearFlag(s, Core.flag_check)
    s.lastGlobalVersion = Core.globalVersion.contents
  } else {
    runComputedCycle(s, ~clearPending=true)
  }

  if oldLevel == 0 {
    s.level = computeSubsLevel(s)
  }
}

// Run an effect's body once: the previous run's cleanup first, then the body,
// whose return value is the next cleanup.
let runEffectBodyUntraced = (observer: Core.observer): unit => {
  switch observer.cleanup {
  | Some(cleanup) =>
    observer.cleanup = None
    cleanup()
  | None => ()
  }
  // A run that throws leaves no cleanup. That includes `NotReady`, which the
  // callers below take as the run ending normally (see `retrackLiveEffect`).
  observer.cleanup = observer.run()
}

let runEffectBody = (observer: Core.observer): unit =>
  if Debug.enabled.contents {
    Debug.runStart(Obj.magic(observer))
    try {
      runEffectBodyUntraced(observer)
    } catch {
    | exn =>
      Debug.runEnd(Obj.magic(observer), ~changed=true, ~threw=switch exn {
        | Core.NotReady => false
        | _ => true
        })
      throw(exn)
    }
    Debug.runEnd(Obj.magic(observer), ~changed=true, ~threw=false)
  } else {
    runEffectBodyUntraced(observer)
  }

// Release an effect: its cleanup runs once, its dependencies are unlinked, and
// a run the queue still owes it becomes a no-op.
let disposeEffect = (observer: Core.observer): unit => {
  if !Core.isDisposed(observer) {
    Core.setDisposed(observer)
    if Debug.enabled.contents {
      Debug.unlinkedAll(Obj.magic(observer), observer.firstDep)
      Debug.disposed(Obj.magic(observer))
    }
    switch observer.cleanup {
    | Some(cleanup) =>
      observer.cleanup = None
      cleanup()
    | None => ()
    }
    Core.clearDeps(observer)
  }
}

// Retrack an effect (with link reuse)
let rec retrackEffect = (observer: Core.observer): unit => {
  // Disposed while queued: dequeue without running, or the run would re-track
  // the effect's dependencies and resurrect it.
  if Core.isDisposed(observer) {
    Core.clearPending(observer)
  } else {
    retrackLiveEffect(observer)
  }
}

and retrackLiveEffect = (observer: Core.observer): unit => {
  let oldLevel = observer.level
  let previousTrackingVersion = currentTrackingVersion.contents

  // Increment tracking version for this cycle
  Core.trackingVersion := Core.trackingVersion.contents + 1
  currentTrackingVersion.contents = Core.trackingVersion.contents

  // DON'T clear deps - we'll reuse existing links
  Core.clearPending(observer)

  let prev = currentObserver.contents
  let prevCursor = currentObserverDepCursor.contents
  currentObserver := Some(observer)
  currentObserverDepCursor := observer.firstDep
  // Traced here rather than through runEffectBody, so that the dependencies
  // the sweep below drops are reported inside the run that dropped them.
  let debug = Debug.enabled.contents
  if debug {
    Debug.runStart(Obj.magic(observer))
  }

  // An effect that read a value not there yet is waiting, not failing: it has
  // subscribed to what it read, and runs again when that changes. So
  // `NotReady` ends the run like a normal return. Caught here, in the run's
  // one `try`, rather than around the body, which would put a second one on
  // every run.
  switch runEffectBodyUntraced(observer) {
  | () => ()
  | exception Core.NotReady => ()
  | exception exn =>
    currentObserver := prev
    currentObserverDepCursor := prevCursor
    currentTrackingVersion.contents = previousTrackingVersion
    if debug {
      Debug.runEnd(Obj.magic(observer), ~changed=true, ~threw=true)
    }
    throw(exn)
  }

  {
    // After run: unlink stale deps (version != current)
    let link = ref(observer.firstDep)
    while link.contents !== None {
      switch link.contents {
      | Some(l) =>
        let next = l.nextDep
        if l.lastTrackedVersion !== currentTrackingVersion.contents {
          // Stale - unlink from source's subscriber list and our dep list
          Core.unlinkFromSubs(l)
          Core.unlinkFromDeps(observer, l)
          if Debug.enabled.contents {
            Debug.unlinked(Obj.magic(l.subs), Obj.magic(observer))
          }
        }
        link := next
      | None => ()
      }
    }

    Core.clearDirty(observer)
    currentObserver := prev
    currentObserverDepCursor := prevCursor
    currentTrackingVersion.contents = previousTrackingVersion
    if debug {
      Debug.runEnd(Obj.magic(observer), ~changed=true, ~threw=false)
    }
  }

  if oldLevel == 0 {
    observer.level = computeLevel(observer)
  }
}

// Flush pending observers
let flush = (): unit => {
  flushing := true

  try {
    while pendingEffects->Array.length > 0 || pendingComputedSubs->Array.length > 0 {
      // Process computeds first (they might trigger more effects)
      if pendingComputedSubs->Array.length > 0 {
        let computedsLength = pendingComputedSubs->Array.length
        if computedsLength > 1 && pendingComputedNeedsSort.contents {
          // Sort by level
          pendingComputedSubs->Array.sort(compareSubsByLevel)->ignore
          pendingComputedNeedsSort := false
        }
        let i = ref(0)
        while i.contents < computedsLength {
          switch pendingComputedSubs->Array.get(i.contents) {
          | Some(subs) => retrackComputed(subs)
          | None => ()
          }
          i := i.contents + 1
        }
        drainProcessedPrefix(pendingComputedSubs, computedsLength)
        if pendingComputedSubs->Array.length == 0 {
          pendingComputedNeedsSort := false
        }
      }

      // Then process effects
      if pendingEffects->Array.length > 0 {
        let effectsLength = pendingEffects->Array.length
        if effectsLength > 1 && pendingEffectsNeedsSort.contents {
          pendingEffects->Array.sort(compareEffectsByLevel)->ignore
          pendingEffectsNeedsSort := false
        }
        let i = ref(0)
        while i.contents < effectsLength {
          switch pendingEffects->Array.get(i.contents) {
          | Some(effect) => retrackEffect(effect)
          | None => ()
          }
          i := i.contents + 1
        }
        drainProcessedPrefix(pendingEffects, effectsLength)
        if pendingEffects->Array.length == 0 {
          pendingEffectsNeedsSort := false
        }
      }
    }

    flushing := false
  } catch {
  | exn =>
    flushing := false
    throw(exn)
  }
}

// Notify all subscribers of a signal (traverse linked list)
// Marks computeds dirty transitively.
// Direct effects are queued immediately.
// Effects reached through dirty computeds are deferred until parent computed recompute.
let notifySubs = (subs: Core.subs): unit => {
  // Fast path: no subscribers, nothing to notify.
  if subs.first === None {
    ()
  } else if !Core.isComputed(subs) && subs.computedSubscriberCount == 0 {
    // Fast path for plain signals with direct effect subscribers only.
    let link = ref(subs.first)
    while link.contents !== None {
      switch link.contents {
      | Some(l) =>
        addEffectToPending(l.observer)
        link := l.nextSub
      | None => ()
      }
    }
  } else {
    dirtyQueue->Array.push(subs)->ignore

    let i = ref(0)
    while i.contents < dirtyQueue->Array.length {
      let currentSubs = dirtyQueue->Array.get(i.contents)
      // The node that changed is first in the queue: its own subscribers are
      // stale for certain. Further down, a subscriber is only maybe stale when
      // the computed it is reached through might come out unchanged: one with
      // a custom `equals`, or one that is itself only maybe stale. A plain
      // computed always counts as changed when it recomputes, so a check
      // behind it could never save anything.
      let maybe = switch currentSubs {
      | Some(s) =>
        i.contents > 0 &&
          (s.deferEffectsUntilRecompute || Int.bitwiseAnd(s.flags, Core.flag_check) !== 0)
      | None => false
      }
      i := i.contents + 1
      switch currentSubs {
      | None => ()
      | Some(s) =>
        let link = ref(s.first)
        while link.contents !== None {
          switch link.contents {
          | Some(l) =>
            // The observer field might be a real observer (effect) or a subs (computed)
            let linkedSubs = (Obj.magic(l.observer): Core.subs)
            if Core.isComputed(linkedSubs) {
              // It's a computed - mark dirty and propagate transitively
              if !Core.isSubsDirty(linkedSubs) {
                Core.setSubsDirty(linkedSubs)
                if maybe {
                  Core.setFlag(linkedSubs, Core.flag_check)
                }
                dirtyQueue->Array.push(linkedSubs)->ignore
              } else if !maybe {
                // Already marked through another path, maybe as a check: a
                // path that changes it for certain makes it certain.
                Core.clearFlag(linkedSubs, Core.flag_check)
              }
            } else {
              // It's an effect.
              // If reached via a dirty computed, defer effect until computed recompute.
              // This lets computed equality short-circuit downstream effect runs.
              if Core.isComputed(s) {
                if s.deferEffectsUntilRecompute {
                  addComputedToPending(s)
                } else {
                  addEffectToPending(l.observer)
                }
              } else {
                addEffectToPending(l.observer)
              }
            }
            link := l.nextSub
          | None => ()
          }
        }
      }
    }
    clearArray(dirtyQueue)
  }

  if (pendingEffects->Array.length > 0 || pendingComputedSubs->Array.length > 0) && !flushing.contents {
    flush()
  }
}

// Schedule an effect for execution
let schedule = (observer: Core.observer): unit => {
  addEffectToPending(observer)
  if !flushing.contents {
    flush()
  }
}

// Batch multiple updates
let batch = fn => {
  let wasFlushing = flushing.contents
  flushing := true
  // The batch's events end after its flush, so a devtool sees one batch as the
  // writes in it and everything they caused.
  let debug = Debug.enabled.contents
  if debug {
    Debug.batchStart()
  }

  try {
    let result = fn()
    if !wasFlushing {
      flushing := false
      if pendingEffects->Array.length > 0 || pendingComputedSubs->Array.length > 0 {
        flush()
      }
    }
    if debug {
      Debug.batchEnd()
    }
    result
  } catch {
  | exn =>
    if !wasFlushing {
      flushing := false
    }
    if debug {
      Debug.batchEnd()
    }
    throw(exn)
  }
}

// Execute without tracking dependencies
let untrack = (fn: unit => 'a): 'a => {
  let prevComputed = currentComputedSubs.contents
  let prevObserver = currentObserver.contents
  let prevComputedCursor = currentComputedDepCursor.contents
  let prevObserverCursor = currentObserverDepCursor.contents
  currentComputedSubs := None
  currentObserver := None
  currentComputedDepCursor := None
  currentObserverDepCursor := None
  try {
    let result = fn()
    currentComputedSubs := prevComputed
    currentObserver := prevObserver
    currentComputedDepCursor := prevComputedCursor
    currentObserverDepCursor := prevObserverCursor
    result
  } catch {
  | exn =>
    currentComputedSubs := prevComputed
    currentObserver := prevObserver
    currentComputedDepCursor := prevComputedCursor
    currentObserverDepCursor := prevObserverCursor
    throw(exn)
  }
}
