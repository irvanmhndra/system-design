# Searches to try the search box with. The pipeline builds the first version from them.
if Phrase.none?
  counts = Corpus.new(20_000).counts
  SearchLog.add(SecureRandom.uuid, Time.now.utc.beginning_of_hour, counts.map { |phrase, count| [ phrase, count, count ] })
  puts "#{counts.size} phrases"
end
