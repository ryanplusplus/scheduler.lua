local ffi = require 'cffi'

ffi.cdef [[
  typedef struct timespec {
    long tv_sec;
    long tv_nsec;
  } timespec;
  int clock_gettime(int clk_id, struct timespec* tp);
  int usleep(unsigned int usec);
]]

-- CLOCK_MONOTONIC is 1 on Linux and 6 on macOS. A monotonic clock
-- never jumps backwards/forwards with NTP or manual clock changes,
-- unlike gettimeofday, so wakeup ordering and sleep durations stay
-- correct.
local CLOCK_MONOTONIC = ffi.os == 'OSX' and 6 or 1

---Creates a new coroutine scheduler.
local function Scheduler()
  local tasks = {
    ready = {},
    sleeping = {}
  }

  -- First error raised by a scheduled task, delivered to the coroutine
  -- that resumed the kernel once the kernel next goes idle. Storing it
  -- (rather than re-raising in the kernel) keeps other tasks running
  -- and leaves the kernel alive for reuse.
  local pending_error = nil
  -- Unique marker so error delivery is distinguishable from the
  -- argument-less yield used when the kernel parks idle.
  local error_marker = {}
  -- Coroutine that resumed the kernel via resume_kernel(). Used to
  -- detect "only the caller is left ready" (see kernel loop below).
  local kernel_caller = nil

  -- Coroutines removed via destroy(). Paused coroutines are in neither
  -- queue, so queue removal alone can't stop a later resume(); this
  -- set lets destroy() suppress them too.
  local destroyed = {}

  local function current_msec()
    local t = ffi.new('timespec')
    assert(ffi.C.clock_gettime(CLOCK_MONOTONIC, t) == 0, 'clock_gettime failed')
    -- ffi.tonumber: on Lua 5.2 cffi returns 64-bit fields as boxed cdata,
    -- which the builtin tonumber turns into nil.
    return ffi.tonumber(t.tv_sec) * 1000 + ffi.tonumber(t.tv_nsec) / 1e6
  end

  -- usleep takes an unsigned int, so a single call wraps around after
  -- ~71 minutes and a negative value becomes a huge unsigned one
  -- (hanging the scheduler). Clamp to >= 0 and sleep in chunks of at
  -- most 1 second; the kernel loop re-checks the wakeup time after
  -- each chunk, so early returns (e.g. signals) are also handled.
  local function sleep_msec(msec)
    local remaining = math.floor(math.max(msec, 0) * 1000)
    while remaining > 0 do
      local chunk = math.min(remaining, 1000000)
      ffi.C.usleep(chunk)
      remaining = remaining - chunk
    end
  end

  local function resume_task(co, ...)
    if destroyed[co] then
      return
    end
    local status = coroutine.status(co)
    if status == 'suspended' then
      local ok, err = coroutine.resume(co, ...)
      if not ok and pending_error == nil then
        pending_error = err
      end
    elseif status == 'normal' then
      -- co is an ancestor of the kernel (e.g. the main coroutine that
      -- resumed the kernel via pause()). Resuming it directly would
      -- error, so yield the kernel back to it with the arguments:
      -- control returning to co is how it is "resumed".
      coroutine.yield(...)
    else
    -- 'dead' (stale entry for a finished task) or 'running' (the
    -- kernel itself): nothing to do.
    end
  end

  local kernel = coroutine.create(function()
    while true do
      local current_msec = current_msec()

      while #tasks.sleeping > 0 and tasks.sleeping[1].wakeup <= current_msec do
        local co = table.remove(tasks.sleeping, 1).co
        table.insert(tasks.ready, { co = co })
      end

      if #tasks.sleeping == 0 and #tasks.ready == 1
        and tasks.ready[1].co == kernel_caller
        and tasks.ready[1].args == nil then
        -- Only the coroutine that resumed the kernel is left ready
        -- (e.g. it called yield() and re-queued itself) and its entry
        -- carries no resume() arguments. Return to it instead of
        -- resuming it, so a pending task error can be delivered and
        -- the kernel can park idle. Its stale ready entry is dropped;
        -- a subsequent yield() re-queues it. An args-bearing entry
        -- falls through to resume_task, whose 'normal' branch yields
        -- the kernel back to the caller with those arguments.
        table.remove(tasks.ready, 1)
        if pending_error ~= nil then
          local err = pending_error
          pending_error = nil
          coroutine.yield(error_marker, err)
        else
          coroutine.yield()
        end
      elseif #tasks.ready > 0 then
        local task = table.remove(tasks.ready, 1)
        resume_task(task.co, table.unpack(task.args or {}))
      elseif #tasks.sleeping > 0 then
        sleep_msec(tasks.sleeping[1].wakeup - current_msec)
      else
        -- Idle: park the kernel instead of returning, so it stays
        -- 'suspended' and resume_kernel() can restart it when work is
        -- queued again (e.g. spawn() followed by yield()). Breaking
        -- here would leave the kernel 'dead' and unusable.
        if pending_error ~= nil then
          local err = pending_error
          pending_error = nil
          coroutine.yield(error_marker, err)
        else
          coroutine.yield()
        end
      end
    end
  end)

  local function resume_kernel()
    if coroutine.status(kernel) == 'suspended' then
      kernel_caller = coroutine.running()
      local ok, first, second = coroutine.resume(kernel)
      kernel_caller = nil
      if not ok then
        -- Kernel itself errored; surface it instead of returning the
        -- error message as if it were a pause() argument.
        error(first, 0)
      end
      if first == error_marker then
        -- A scheduled task errored; re-raise it in the caller that
        -- resumed the kernel (e.g. yield()/sleep()/pause()).
        error(second, 0)
      end
      return first, second
    else
      return coroutine.yield()
    end
  end

  ---Returns the current coroutine.
  ---@return thread
  local function current()
    return (coroutine.running())
  end

  ---Creates a new coroutine and adds it to the ready queue.
  ---@param f function
  local function spawn(f)
    local co = coroutine.create(f)
    table.insert(tasks.ready, { co = co })
    return co
  end

  -- True if a resume() entry for co is already waiting. Entries from
  -- resume() carry args; entries from spawn()/yield() (and sleeping
  -- coroutines promoted on wakeup) do not. The latter must not block
  -- a resume(): the task may not have reached its pause() yet, and the
  -- resume entry is what delivers the pause() arguments.
  local function has_resume_entry(co)
    for _, task in ipairs(tasks.ready) do
      if task.co == co and task.args ~= nil then
        return true
      end
    end
    return false
  end

  local function remove_all(queue, co)
    for i = #queue, 1, -1 do
      if queue[i].co == co then
        table.remove(queue, i)
      end
    end
  end

  ---Removes a coroutine from the scheduler. It is removed from the ready
  ---queue and will not resume if sleeping.
  ---@param co thread
  local function destroy(co)
    destroyed[co] = true
    remove_all(tasks.ready, co)
    remove_all(tasks.sleeping, co)
  end

  ---Pauses the current coroutine and allows other coroutines to run. The
  ---coroutine is immediately added to the ready queue.
  local function yield()
    local co = coroutine.running()
    table.insert(tasks.ready, { co = co })
    resume_kernel()
  end

  ---Pauses coroutine for a given number of milliseconds and allows other
  ---coroutines to run.
  ---@param msec number
  local function sleep(msec)
    local task = {
      co = coroutine.running(),
      wakeup = current_msec() + msec
    }
    local i = #tasks.sleeping
    while i >= 1 and tasks.sleeping[i].wakeup > task.wakeup do
      i = i - 1
    end
    table.insert(tasks.sleeping, i + 1, task)
    resume_kernel()
  end

  ---Pauses a coroutine and allows other coroutines to run. The coroutine is
  ---only resumed when `resume` is called and returns any arguments passed to
  ---`resume`.
  ---@return any
  local function pause()
    return resume_kernel()
  end

  ---Resumes a coroutine with optional arguments. Arguments are used as return
  ---values for `pause`.
  ---@param co thread
  ---@vararg any
  local function resume(co, ...)
    -- Don't enqueue a second resume entry for a coroutine that
    -- already has one waiting: it would resume twice (or deliver
    -- stale arguments). Dead coroutines can never run again, so
    -- ignore them as well.
    if not destroyed[co] and coroutine.status(co) ~= 'dead' and not has_resume_entry(co) then
      table.insert(tasks.ready, { co = co, args = { ... } })
    end
  end

  return {
    current = current,
    spawn = spawn,
    destroy = destroy,
    yield = yield,
    sleep = sleep,
    pause = pause,
    resume = resume
  }
end

return Scheduler
