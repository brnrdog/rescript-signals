// A computed never compares through `equals` on its own account: freshness is
// decided by the dirty flag, and a custom `equals` is consulted by the
// scheduler when the value is recomputed. This is what the record carries so
// that `Signal.set` on a computed still behaves as it always did.
let neverEquals: ('a, 'a) => bool = (_a, _b) => false

// Build the computed: one subs record (which is also its observer), one signal
// record pointing at it, and the subs pointing back so the scheduler can store
// each recomputed value. The consumer's function is stored as is — no wrapper
// closure per computed.
let makeWith = (
  compute: unit => 'a,
  ~equals: ('a, 'a) => bool,
  ~deferEffectsUntilRecompute: bool,
  ~name: option<string>,
): Signal.t<'a> => {
  let id = Id.make()
  let subs = Core.makeComputedSubs(compute, ~deferEffectsUntilRecompute)
  let debug = Debug.enabled.contents
  if debug {
    Debug.created(~target=Obj.magic(subs), ~id, ~kind=#Computed, ~name)
    Debug.runStart(Obj.magic(subs))
  }

  // Initial computation under tracking to establish dependencies. Lighter
  // than a recompute cycle: nothing to sweep, nothing downstream to notify,
  // and the level waits for the first recompute. A failure is held for the
  // first read rather than thrown from here, like any later run's.
  let prev = Scheduler.currentComputedSubs.contents
  let prevCursor = Scheduler.currentComputedDepCursor.contents
  let loadingBefore = Scheduler.loadingReads.contents
  Scheduler.currentComputedSubs := Some(subs)
  let initialValue: 'a = switch compute() {
  | value => value
  | exception exn => {
      Core.setFlag(subs, Core.flag_errored)
      subs.error = Core.thrownValue(exn)
      Obj.magic(Core.noCell)
    }
  }
  Scheduler.currentComputedSubs := prev
  Scheduler.currentComputedDepCursor := prevCursor
  if Scheduler.loadingReads.contents > loadingBefore {
    Core.setFlag(subs, Core.flag_deps_loading)
  }

  let signal: Signal.t<'a> = {
    id,
    value: initialValue,
    equals,
    name,
    subs,
  }
  subs.cell = Obj.magic(signal)
  // One result so far: the first recompute compares against it.
  subs.version = 1
  subs.lastGlobalVersion = Core.globalVersion.contents
  Core.clearSubsDirty(subs)
  // After the value is stored, so a hook can inspect it from RunEnd.
  if debug {
    Debug.runEnd(Obj.magic(subs), ~changed=true, ~threw=Core.isErrored(subs))
  }

  signal
}

let make = (
  compute: unit => 'a,
  ~name: option<string>=?,
  ~equals: option<('a, 'a) => bool>=?,
): Signal.t<'a> =>
  switch equals {
  | Some(equals) => makeWith(compute, ~equals, ~deferEffectsUntilRecompute=true, ~name)
  | None => makeWith(compute, ~equals=neverEquals, ~deferEffectsUntilRecompute=false, ~name)
  }

// Computeds detach from their sources on their own once they lose their last
// subscriber, so this is only needed to release one that is still subscribed.
// The computed stays usable: the next read rebuilds its dependencies.
let dispose = (signal: Signal.t<'a>): unit => {
  let subs = signal.subs
  if Debug.enabled.contents {
    Debug.unlinkedAll(Obj.magic(subs), subs.firstDep)
    Debug.disposed(Obj.magic(subs))
  }
  Core.clearSubsDeps(subs)
  Core.markDetached(subs)
  Core.setSubsDirty(subs)
  // With no dependencies left there is nothing to check: it must recompute.
  Core.clearFlag(subs, Core.flag_check)
}
