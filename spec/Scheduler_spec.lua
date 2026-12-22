local Scheduler = require 'Scheduler'
local mach = require 'mach'

describe('Scheduler', function()
  local f1 = mach.mock_function('f1')
  local f2 = mach.mock_function('f2')

  local function nothing_should_happen()
    return mach.mock_function().may_be_called()
  end

  it('should get the current coroutine', function()
    local scheduler = Scheduler()

    assert.are.same(coroutine.running(), scheduler.current())

    local spawned_co
    local co = scheduler.spawn(function()
      spawned_co = scheduler.current()
    end)

    scheduler.yield()

    assert.are.same(co, spawned_co)
  end)

  it('should allow the main coroutine to yield', function()
    local scheduler = Scheduler()
    scheduler.yield()
  end)

  it('should run ready coroutines in FIFO order', function()
    local scheduler = Scheduler()

    scheduler.spawn(function()
      f1()
    end)

    scheduler.spawn(function()
      f2()
    end)

    f1.should_be_called()
      .and_then(f2.should_be_called())
      .when(function()
        scheduler.yield()
      end)
  end)

  it('should resume yielded coroutines', function()
    local scheduler = Scheduler()

    scheduler.spawn(function()
      f1()
      scheduler.yield()
      f2()
    end)

    f1.should_be_called()
      .when(function()
        scheduler.yield()
      end)

    f2.should_be_called()
      .when(function()
        scheduler.yield()
      end)
  end)

  it('should allow a coroutine to be paused and resumed', function()
    local scheduler = Scheduler()

    local co = scheduler.spawn(function()
      scheduler.pause()
      f1()
    end)

    nothing_should_happen()
      .when(function()
        scheduler.yield()
      end)

    f1.should_be_called()
      .when(function()
        scheduler.resume(co)
        scheduler.yield()
      end)
  end)

  it('should allow the main coroutine to be paused and resumed', function()
    local scheduler = Scheduler()

    local co = scheduler.current()

    scheduler.spawn(function()
      scheduler.resume(co, 5)
    end)

    assert.are.same(5, scheduler.pause())
  end)

  it('should allow a coroutine to be paused and resumed with arguments', function()
    local scheduler = Scheduler()

    local co = scheduler.spawn(function()
      f1(scheduler.pause())
    end)

    f1.should_be_called_with(1, 2, 3)
      .when(function()
        scheduler.resume(co, 1, 2, 3)
        scheduler.yield()
      end)
  end)

  it('should run a resumed coroutine after other ready coroutines', function()
    local scheduler = Scheduler()

    local co = scheduler.spawn(function()
      scheduler.pause()
      f1()
    end)

    scheduler.spawn(function()
      f2()
    end)

    scheduler.resume(co)

    f2.should_be_called()
      .and_then(f1.should_be_called())
      .when(function()
        scheduler.yield()
      end)
  end)

  it('should allow the main coroutine to sleep', function()
    local scheduler = Scheduler()
    scheduler.sleep(10)
  end)

  it('should allow coroutines to sleep', function()
    local scheduler = Scheduler()

    scheduler.spawn(function()
      f1()
      scheduler.yield()
      f2()
    end)

    f1.should_be_called()
      .and_then(f2.should_be_called())
      .when(function()
        scheduler.sleep(50)
      end)
  end)

  it('should allow sleeping for zero or negative milliseconds', function()
    local scheduler = Scheduler()

    scheduler.spawn(function()
      scheduler.sleep(0)
      scheduler.sleep(-10)
      f1()
    end)

    f1.should_be_called()
      .when(function()
        scheduler.sleep(10)
      end)
  end)

  it('should sleep for more than one second', function()
    local scheduler = Scheduler()

    scheduler.spawn(function()
      scheduler.sleep(1500)
      f1()
    end)

    f1.should_be_called()
      .when(function()
        scheduler.sleep(1600)
      end)
  end)

  it('should resume coroutines with equal wake times in FIFO order', function()
    local scheduler = Scheduler()

    scheduler.spawn(function()
      scheduler.sleep(10)
      f1()
    end)

    scheduler.spawn(function()
      scheduler.sleep(10)
      f2()
    end)

    f1.should_be_called()
      .and_then(f2.should_be_called())
      .when(function()
        scheduler.sleep(20)
      end)
  end)

  it('should resume sleeping coroutines in the order that they wake', function()
    local scheduler = Scheduler()

    scheduler.spawn(function()
      scheduler.sleep(2)
      f1()
    end)

    scheduler.spawn(function()
      scheduler.sleep(1)
      f2()
    end)

    f2.should_be_called()
      .and_then(f1.should_be_called())
      .when(function()
        scheduler.sleep(10)
      end)
  end)

  it('should be reusable after going idle', function()
    local scheduler = Scheduler()

    scheduler.spawn(function()
      f1()
    end)

    f1.should_be_called()
      .when(function()
        scheduler.yield()
      end)

    -- Kernel has now gone idle; spawning again and yielding must
    -- still run the new coroutine instead of erroring.
    scheduler.spawn(function()
      f2()
    end)

    f2.should_be_called()
      .when(function()
        scheduler.yield()
      end)
  end)

  it('should propagate errors from spawned coroutines', function()
    local scheduler = Scheduler()

    scheduler.spawn(function()
      error('boom')
    end)

    assert.has_error(function()
      scheduler.yield()
    end, 'boom')
  end)

  it('should still run other tasks when a task errors', function()
    local scheduler = Scheduler()
    local ran = false

    scheduler.spawn(function()
      error('boom')
    end)
    scheduler.spawn(function()
      ran = true
    end)

    assert.has_error(function()
      scheduler.yield()
    end, 'boom')
    assert.is_true(ran)

    -- Scheduler is still usable after the error.
    scheduler.spawn(function()
      f1()
    end)
    f1.should_be_called()
      .when(function()
        scheduler.yield()
      end)
  end)

  it('should allow a spawned coroutine to be destroyed', function()
    local scheduler = Scheduler()
    local destroyed_successfully = true

    local co = scheduler.spawn(function()
      destroyed_successfully = false
    end)
    scheduler.destroy(co)

    scheduler.yield()
    assert.is_true(destroyed_successfully)
  end)

  it('should not resume a coroutine that is already queued', function()
    local scheduler = Scheduler()
    local runs = 0

    local co = scheduler.spawn(function()
      runs = runs + 1
    end)
    scheduler.resume(co)
    scheduler.resume(co)

    scheduler.yield()
    assert.are.equal(1, runs)
  end)

  it('should not resume a sleeping coroutine twice', function()
    local scheduler = Scheduler()
    local runs = 0

    local co = scheduler.spawn(function()
      scheduler.sleep(10)
      runs = runs + 1
    end)

    scheduler.yield() -- let the coroutine fall asleep
    scheduler.resume(co)
    scheduler.resume(co)
    scheduler.sleep(11)

    assert.are.equal(1, runs)
  end)

  it('should ignore resuming a dead coroutine', function()
    local scheduler = Scheduler()
    local runs = 0

    local co = scheduler.spawn(function()
      runs = runs + 1
    end)
    scheduler.yield()
    assert.are.equal(1, runs)

    scheduler.resume(co)
    scheduler.yield()
    assert.are.equal(1, runs)
  end)

  it('should allow a paused coroutine to be destroyed', function()
    local scheduler = Scheduler()
    local destroyed_successfully = true

    local co = scheduler.spawn(function()
      scheduler.pause()
      destroyed_successfully = false
    end)

    scheduler.yield() -- let the coroutine reach pause()
    scheduler.destroy(co)
    scheduler.resume(co)
    scheduler.yield()
    assert.is_true(destroyed_successfully)
  end)

  it('should not resume a paused coroutine twice', function()
    local scheduler = Scheduler()
    local runs = 0

    local co = scheduler.spawn(function()
      scheduler.pause()
      runs = runs + 1
    end)

    scheduler.yield() -- let the coroutine reach pause()
    scheduler.resume(co)
    scheduler.resume(co)
    scheduler.yield()
    assert.are.equal(1, runs)
  end)

  it('should run a coroutine spawned after the scheduler has drained', function()
    local scheduler = Scheduler()

    scheduler.spawn(function()
      f1()
    end)
    f1.should_be_called()
      .when(function()
        scheduler.yield()
      end) -- scheduler goes idle here

    scheduler.spawn(function()
      scheduler.sleep(10)
      f2()
    end)

    f2.should_be_called()
      .when(function()
        scheduler.sleep(20)
      end)
  end)

  it('should allow a sleeping coroutine to be destroyed', function()
    local scheduler = Scheduler()
    local destroyed_successfully = true

    local co = scheduler.spawn(function()
      scheduler.sleep(10)
      destroyed_successfully = false
    end)

    scheduler.yield()
    scheduler.destroy(co)
    scheduler.sleep(11)
    assert.is_true(destroyed_successfully)
  end)
end)
