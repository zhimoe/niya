import std/locks

type
  MutexStorage = object
    raw: Lock
  SharedMutex* = ref MutexStorage

proc `=destroy`(m: var MutexStorage) =
  deinitLock(m.raw)

proc newSharedMutex*(): SharedMutex =
  new(result)
  initLock(result.raw)

proc acquire*(m: SharedMutex) = acquire(m.raw)
proc release*(m: SharedMutex) = release(m.raw)
