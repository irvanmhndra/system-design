module Raft
  # One member's part of Raft, as rules only: messages and ticks go in, messages and
  # committed entries come out. No network, no clock, no threads. Whoever drives it
  # must write the storage to the disk before sending what came out: a vote or an
  # entry that is forgotten after a crash could make two leaders, or lose a commit.
  class Node
    MAX_ENTRIES = 100

    attr_reader :id, :term, :role, :leader, :commit, :applied

    def initialize(id, ids, storage, election: 10, heartbeat: 1, random: Random.new, pre_vote: true, check_quorum: true)
      @id = id
      @ids = ids.sort
      @others = @ids - [ id ]
      @storage = storage
      @term = storage.term
      @vote = storage.vote
      # Only what is in the snapshot is known to be committed. The rest the leader says.
      @commit = @applied = storage.snapshot_index
      @election = election
      @heartbeat = heartbeat
      @random = random
      @pre_vote = pre_vote
      @check_quorum = check_quorum
      @outbox = []
      @reads = []
      @ready_reads = []
      @read_seq = 0
      @progress = {}
      become_follower(@term, nil)
    end

    def leader? = @role == :leader
    def quorum = @ids.size / 2 + 1
    def last_index = @storage.last_index
    def last_term = @storage.term_at(last_index)

    def tick
      @elapsed += 1
      if leader?
        if (@beat_elapsed += 1) >= @heartbeat
          @beat_elapsed = 0
          broadcast_heartbeat
        end
        # A leader that hasn't heard from most of the others for a while is probably
        # cut off. Others may have chosen a new one already; better to stop.
        if @check_quorum && @elapsed >= @election
          @elapsed = 0
          heard = @progress.count { |_, progress| progress[:active] }
          @progress.each_value { |progress| progress[:active] = false }
          become_follower(@term, nil) if heard + 1 < quorum
        end
      elsif @elapsed >= @timeout
        campaign(@pre_vote ? :pre : :real)
      end
    end

    def step(message)
      type, from, term = message.values_at("type", "from", "term")
      if term > @term
        # Heard from a leader just now: whoever wants an election is the one cut off.
        return if %w[pre_vote vote].include?(type) && @check_quorum && @leader && @elapsed < @election

        # Asking first changes nobody's term. Only a real election does.
        become_follower(term, %w[append heartbeat snapshot].include?(type) ? from : nil) unless type == "pre_vote" || (type == "pre_vote_reply" && message["granted"])
      elsif term < @term
        # From the past. An old leader learns this way that there is a newer one.
        if %w[append heartbeat snapshot].include?(type)
          send_to(from, "type" => "append_reply", "term" => @term, "success" => false, "index" => -1)
        elsif type == "pre_vote"
          send_to(from, "type" => "pre_vote_reply", "term" => @term, "granted" => false)
        end
        return
      end

      case type
      when "pre_vote", "vote" then answer_vote(message)
      when "pre_vote_reply" then count_vote(message) if @role == :pre_candidate
      when "vote_reply" then count_vote(message) if @role == :candidate
      when "append" then follow(from) && append(message)
      when "heartbeat" then follow(from) && heartbeat(message)
      when "snapshot" then follow(from) && install(message)
      when "append_reply" then append_reply(message) if leader?
      when "heartbeat_reply" then heartbeat_reply(message) if leader?
      end
    end

    # Returns the index and term the entry got. It is committed when it is applied
    # at that index with that term; another term there means it was lost.
    def propose(command)
      raise Refused.new("not_leader", leader: @leader) unless leader?

      index = last_index + 1
      @storage.append(index, [ [ @term, command ] ])
      maybe_commit
      [ index, @term ]
    end

    # Sends what is new. Called once after many proposals, not after each.
    def replicate
      @others.each { |peer| send_append(peer) } if leader?
    end

    # A read that sees everything committed before it. The leader notes how far it
    # has committed and asks the others whether it still leads. Once most say yes,
    # the read may be answered from any state at least that far.
    def read(ctx)
      raise Refused.new("not_leader", leader: @leader) unless leader?
      # A new leader doesn't know how far the old one committed, until it has committed
      # something itself.
      raise Refused, "not_ready" unless @storage.term_at(@commit) == @term
      return @ready_reads << [ ctx, @commit ] if @others.empty?

      @reads << { ctx:, index: @commit, seq: @read_seq += 1, acks: Set[@id] }
      broadcast_heartbeat
    end

    def compact(index, data)
      @storage.compact(index, data) if index > @storage.snapshot_index && index <= @applied
    end

    def messages! = @outbox.slice!(0..)
    # [ctx, index]: may be answered once applied has reached index. Index nil: failed.
    def ready_reads! = @ready_reads.slice!(0..)
    # A snapshot from the leader, to load before applying anything else.
    def restore! = @restore.tap { @restore = nil }

    # [index, term, command] of what is committed and not applied yet.
    def committed_entries!
      return [] if @commit <= @applied

      entries = @storage.entries(@applied + 1, @commit - @applied).each_with_index.map { |(term, command), i| [ @applied + 1 + i, term, command ] }
      @applied = @commit
      entries
    end

    private

    def send_to(peer, message) = @outbox << message.merge("from" => @id, "to" => peer)
    def persist = @storage.save_state(@term, @vote)

    def reset_timer
      @elapsed = 0
      # Different for each, so that mostly one of them asks first.
      @timeout = @election + @random.rand(@election)
    end

    def become_follower(term, leader)
      if term != @term
        @term = term
        @vote = nil
        persist
      end
      @role = :follower
      @leader = leader
      @ready_reads.concat(@reads.map { |read| [ read[:ctx], nil ] })
      @reads = []
      reset_timer
    end

    def follow(from)
      become_follower(@term, from) unless @role == :follower && @leader == from
      @elapsed = 0
      true
    end

    # Pre-vote: "would you vote for me?", without anybody's term going up. A node
    # that was cut off and comes back would otherwise raise the term and make the
    # leader step down for nothing.
    def campaign(kind)
      if kind == :pre
        @role = :pre_candidate
        term = @term + 1
      else
        @term += 1
        @vote = @id
        persist
        @role = :candidate
        term = @term
      end
      @leader = nil
      @votes = { @id => true }
      reset_timer
      @others.each { |peer| send_to(peer, "type" => kind == :pre ? "pre_vote" : "vote", "term" => term, "last_index" => last_index, "last_term" => last_term) }
      tally
    end

    # Only somebody who has everything I have. So everything committed, which most
    # have, is with the next leader.
    def answer_vote(message)
      pre = message["type"] == "pre_vote"
      up_to_date = message["last_term"] > last_term || (message["last_term"] == last_term && message["last_index"] >= last_index)
      granted = up_to_date && (pre ? message["term"] > @term : [ nil, message["from"] ].include?(@vote))
      if granted && !pre
        @vote = message["from"]
        persist
        reset_timer
      end
      send_to(message["from"], "type" => "#{message['type']}_reply", "term" => pre && granted ? message["term"] : @term, "granted" => granted)
    end

    def count_vote(message)
      @votes[message["from"]] = message["granted"]
      tally
    end

    def tally
      yes = @votes.count { |_, granted| granted }
      if yes >= quorum
        @role == :pre_candidate ? campaign(:real) : become_leader
      elsif @votes.size - yes > @ids.size - quorum
        become_follower(@term, nil)
      end
    end

    def become_leader
      @role = :leader
      @leader = @id
      @beat_elapsed = 0
      reset_timer
      @progress = @others.to_h { |peer| [ peer, { next: last_index + 1, match: 0, state: :probe, paused: false, active: true } ] }
      # Entries of older terms are committed only together with one of this term.
      @storage.append(last_index + 1, [ [ @term, nil ] ])
      maybe_commit
      replicate
    end

    # A follower keeps only what fits to the leader's log at prev_index. If it has
    # something else there, the leader goes back until they agree.
    def append(message)
      prev, prev_term, entries = message.values_at("prev_index", "prev_term", "entries")
      reply = { "type" => "append_reply", "term" => @term, "index" => prev }
      return send_to(message["from"], reply.merge("success" => true, "match" => @commit)) if prev < @commit

      if prev > last_index || @storage.term_at(prev) != prev_term
        return send_to(message["from"], reply.merge("success" => false, "hint" => hint(prev)))
      end

      entries.each_with_index do |(term, _), i|
        at = prev + 1 + i
        next if at <= last_index && @storage.term_at(at) == term

        @storage.truncate(at) if at <= last_index # never a committed one: prev isn't below commit
        @storage.append(at, entries[i..])
        break
      end
      last_new = prev + entries.size
      @commit = [ @commit, [ message["commit"], last_new ].min ].max
      send_to(message["from"], reply.merge("success" => true, "match" => last_new))
    end

    # Where the leader should try next: before all entries of the term that doesn't fit,
    # instead of one entry at a time.
    def hint(prev)
      return last_index + 1 if prev > last_index

      wrong = @storage.term_at(prev)
      index = prev
      index -= 1 while index - 1 > @commit && @storage.term_at(index - 1) == wrong
      index
    end

    def heartbeat(message)
      # The leader sends no more than this one has of its log.
      @commit = [ @commit, [ message["commit"], last_index ].min ].max
      send_to(message["from"], "type" => "heartbeat_reply", "term" => @term, "ctx" => message["ctx"])
    end

    def install(message)
      snapshot = message["snapshot"]
      reply = { "type" => "append_reply", "term" => @term, "success" => true, "index" => snapshot["index"] }
      return send_to(message["from"], reply.merge("match" => @commit)) if snapshot["index"] <= @commit

      if snapshot["index"] <= last_index && @storage.term_at(snapshot["index"]) == snapshot["term"]
        @commit = snapshot["index"] # it has all of it already
      else
        @storage.restore(snapshot)
        @commit = @applied = snapshot["index"]
        @restore = snapshot
      end
      send_to(message["from"], reply.merge("match" => snapshot["index"]))
    end

    # Probe: one message at a time, until the follower says where it is. Then
    # replicate: send on without waiting for answers.
    def send_append(peer)
      progress = @progress[peer]
      return if progress[:state] == :probe && progress[:paused]

      if progress[:next] <= @storage.snapshot_index
        # What it lacks is deleted here. It gets everything at once.
        send_to(peer, "type" => "snapshot", "term" => @term, "snapshot" => @storage.snapshot)
        progress[:paused] = true
        return
      end
      entries = @storage.entries(progress[:next], MAX_ENTRIES)
      return if entries.empty? && progress[:state] == :replicate

      prev = progress[:next] - 1
      send_to(peer, "type" => "append", "term" => @term, "prev_index" => prev, "prev_term" => @storage.term_at(prev), "entries" => entries, "commit" => @commit)
      progress[:state] == :replicate ? progress[:next] += entries.size : progress[:paused] = true
    end

    def broadcast_heartbeat
      @progress.each do |peer, progress|
        send_to(peer, "type" => "heartbeat", "term" => @term, "commit" => [ @commit, progress[:match] ].min, "ctx" => @read_seq)
      end
    end

    def append_reply(message)
      progress = @progress[message["from"]] or return
      progress[:active] = true
      progress[:paused] = false
      if message["success"]
        if message["match"] > progress[:match]
          progress[:match] = message["match"]
          maybe_commit
        end
        progress[:state] = :replicate
        progress[:next] = [ progress[:next], progress[:match] + 1 ].max
      else
        rejected = message["index"]
        # Answers to older messages say nothing about now.
        return if rejected <= progress[:match] || (progress[:state] == :probe && rejected != progress[:next] - 1)

        progress[:state] = :probe
        progress[:next] = message["hint"].clamp(progress[:match] + 1, rejected)
      end
      send_append(message["from"])
    end

    def heartbeat_reply(message)
      progress = @progress[message["from"]] or return
      progress[:active] = true
      progress[:paused] = false
      if progress[:match] < last_index && progress[:next] > last_index
        # Everything was sent, and not all of it arrived.
        progress[:state] = :probe
        progress[:next] = progress[:match] + 1
      end
      send_append(message["from"]) if progress[:match] < last_index

      @reads.each { |read| read[:acks] << message["from"] if read[:seq] <= message["ctx"] }
      if (last = @reads.rindex { |read| read[:acks].size >= quorum })
        # Still leader after the last of them came, so also after the ones before.
        @ready_reads.concat(@reads.shift(last + 1).map { |read| [ read[:ctx], read[:index] ] })
      end
    end

    # Committed: on most machines. And only by counting an entry of this term; an old
    # one can be on most and still be replaced (figure 8 of the paper).
    def maybe_commit
      matched = ([ last_index ] + @progress.values.map { |progress| progress[:match] }).sort[-quorum]
      @commit = matched if matched > @commit && @storage.term_at(matched) == @term
    end
  end
end
