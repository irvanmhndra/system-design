# The work queue is a table. Workers take ready tasks with FOR UPDATE SKIP LOCKED,
# so that two workers never take the same one and nobody waits for a lock.
#
# A taken task has a lease. While it runs, the worker renews the lease; a worker
# that dies stops renewing, the lease runs out, and someone else takes the task.
# Every claim writes a new lease_owner, and every write of the worker checks it:
# a worker that only seemed dead (it was frozen) can't finish a task that was
# given to someone else. That's the fencing token.
module TaskQueue
  class Fenced < StandardError; end
  # Won't get better by trying again: not a video, too long.
  class Permanent < StandardError; end

  CLAIM = <<~SQL.freeze
    UPDATE tasks SET state = 'running', lease_owner = $1, lease_until = now() + make_interval(secs => $2),
           attempts = attempts + 1, updated_at = now()
    WHERE id = (
      SELECT id FROM tasks
      WHERE (state = 'ready' AND run_after <= now()) OR (state = 'running' AND lease_until < now())
      ORDER BY priority, id
      FOR UPDATE SKIP LOCKED
      LIMIT 1
    )
    RETURNING *
  SQL

  module_function

  def lease = Media.settings.lease_seconds

  # The next task for this worker, or nil.
  def claim(worker)
    loop do
      token = "#{worker}/#{SecureRandom.hex(3)}"
      row = Task.connection.exec_query(CLAIM, "claim", [ token, lease ]).first or return nil
      task = Task.instantiate(row)
      # A task whose worker died every time (it crashed the process, or ran out of
      # memory) would otherwise be taken forever.
      return task if task.attempts <= task.max_attempts

      fail!(task, "gave up after #{task.max_attempts} attempts: the worker never finished it", again: false)
    end
  end

  # Runs a claimed task. Returns what happened: :done, :retry, :failed or :lost.
  def run(task)
    step = Steps.for(task)
    result = nil
    heartbeat_at = now
    keep_going = lambda do
      next true if now - heartbeat_at < lease / 3.0

      heartbeat_at = now
      heartbeat(task)
    end
    result = step.perform(keep_going)
    complete(task) { step.commit(result) }
    :done
  rescue Fenced, Ffmpeg::Interrupted
    step.discard(result)
    :lost
  rescue Permanent => e
    fail!(task, e.message, again: false) ? :failed : :lost
  rescue StandardError => e
    step&.discard(result)
    Rails.logger.error("task #{task.id} #{task.kind}: #{e.class}: #{e.message}")
    fail!(task, "#{e.class}: #{e.message}", again: true) ? (task.attempts < task.max_attempts ? :retry : :failed) : :lost
  end

  # Still ours? Renews the lease. False when the task was taken over or cancelled.
  def heartbeat(task)
    Task.where(id: task.id, lease_owner: task.lease_owner, state: "running")
        .update_all([ "lease_until = now() + make_interval(secs => ?), updated_at = now()", lease ]) == 1
  end

  # Marks the task done, writes its result and releases the tasks that waited for
  # it, in one transaction: a crash leaves either all of it or none.
  def complete(task)
    Task.transaction do
      lock_video(task)
      done = Task.where(id: task.id, lease_owner: task.lease_owner, state: "running")
                 .update_all(state: "done", lease_until: nil, finished_at: Time.current, updated_at: Time.current)
      raise Fenced, "task #{task.id} isn't ours any more" unless done == 1

      yield
      # Two tasks finishing at once update the same waiting row; the row lock
      # makes the second see the first's count, so the last one makes it ready.
      Task.connection.exec_update(<<~SQL, "release", [ task.id ])
        UPDATE tasks SET pending_deps = pending_deps - 1, updated_at = now(),
               state = CASE WHEN pending_deps = 1 THEN 'ready' ELSE state END
        WHERE state = 'waiting' AND id IN (SELECT task_id FROM task_edges WHERE depends_on_id = $1)
      SQL
    end
  end

  # Finishing a task touches the tasks that wait for it, and often the video;
  # giving up and deleting touch all of them. In different orders that is a
  # deadlock, so whoever changes more than one of a video's rows locks it first.
  def lock_video(task) = Video.lock.where(id: task.video_id).pick(:id)

  # Again later (with backoff), or never. False if the task wasn't ours.
  def fail!(task, message, again:)
    again &&= task.attempts < task.max_attempts
    Task.transaction do
      lock_video(task)
      attributes = again ? { state: "ready", run_after: Time.current + backoff(task.attempts) } : { state: "failed", finished_at: Time.current }
      moved = Task.where(id: task.id, lease_owner: task.lease_owner, state: "running")
                  .update_all(attributes.merge(last_error: message[0, 1000], lease_until: nil, updated_at: Time.current))
      return false if moved.zero?

      give_up(task, message) unless again
    end
    true
  end

  # 2 s, 4 s, 8 s... with jitter, so that a failing dependency isn't hit by every
  # task at the same moment.
  def backoff(attempts) = Media.settings.retry_seconds * (2**(attempts - 1)) * rand(0.8..1.2)

  # A higher rendition that fails is left out; the video plays in the others.
  # Anything else fails the video.
  def give_up(task, message)
    lowest = Rendition.pictures.where(video_id: task.video_id).order(:height).pick(:name)
    if task.rendition && task.rendition != "audio" && task.rendition != lowest
      Rendition.where(video_id: task.video_id, name: task.rendition).update_all(state: "failed", updated_at: Time.current)
      cancel(Task.where(video_id: task.video_id, rendition: task.rendition))
    else
      Video.where(id: task.video_id, state: "processing").update_all(state: "failed", error: "#{task.kind} failed: #{message}"[0, 500], updated_at: Time.current)
      cancel(Task.where(video_id: task.video_id).where.not(kind: "purge"))
    end
  end

  # Running ones notice at their next heartbeat, and stop.
  def cancel(scope)
    scope.where(state: %w[waiting ready running]).update_all(state: "cancelled", lease_until: nil, finished_at: Time.current, updated_at: Time.current)
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
