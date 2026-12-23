module Flix
  # Where every profile stopped in every title, and what it watched: "continue
  # watching" on any device. Phones send where they are every few seconds, and an
  # old message may arrive after a new one, so the newest by the player's own clock
  # wins, not the last to arrive.
  class Bookmarks
    DONE = 0.95 # of a title watched: it is finished, not to be continued

    def initialize(journal)
      @journal = journal
      @marks = Hash.new { |hash, profile| hash[profile] = {} }
      @lock = Mutex.new # puma answers from many threads
      journal.records.each { |record| apply(record) }
    end

    def save(profile, title, position, at:, device:)
      raise Refused.new("bad_request", "unknown title") unless Catalog.all.include?(title)

      record = { "profile" => profile.to_s, "title" => title, "position" => position.to_f.clamp(0, length), "at" => at.to_f, "device" => device.to_s }
      return false unless @lock.synchronize { newer?(record) }

      # On the disk before anybody is told; applying checks again, so of two saves at
      # once the newer wins whichever finishes last.
      @journal.wait(@journal.append(record))
      apply(record)
      true
    end

    def at(profile, title) = marks(profile).dig(title, "position") || 0.0

    def continuing(profile)
      marks(profile).values.reject { |mark| mark["position"] >= length * DONE || mark["position"] < SEGMENT }.sort_by { |mark| -mark["at"] }
    end

    def watched(profile) = marks(profile).values.sort_by { |mark| -mark["at"] }.map { |mark| mark["title"] }
    def histories = @lock.synchronize { @marks.transform_values(&:keys) }
    def length = Catalog::SEGMENTS * SEGMENT

    private

    # Ties on time go to the larger device name, so every replica picks the same.
    def newer?(record)
      old = @marks[record["profile"]][record["title"]]
      old.nil? || ([ record["at"], record["device"] ] <=> [ old["at"], old["device"] ]).positive?
    end

    def marks(profile) = @lock.synchronize { @marks.key?(profile) ? @marks[profile].dup : {} }
    def apply(record) = @lock.synchronize { @marks[record["profile"]][record["title"]] = record if newer?(record) }
  end

  # Rows for a home page, from plays and histories alone.
  module Rows
    module_function

    # Titles watched by the same profiles, counted: item-to-item, like Amazon's 2003
    # paper. Cheap to keep, and good enough for "because you watched".
    def together(histories)
      counts = Hash.new { |hash, title| hash[title] = Hash.new(0) }
      histories.each_value do |titles|
        titles = titles.uniq.first(50)
        titles.combination(2) do |a, b|
          counts[a][b] += 1
          counts[b][a] += 1
        end
      end
      counts
    end

    def because(title, together, seen, count: 10)
      together.fetch(title, {}).reject { |other, _| seen.include?(other) }.sort_by { |other, n| [ -n, other ] }.first(count).map(&:first)
    end
  end
end
