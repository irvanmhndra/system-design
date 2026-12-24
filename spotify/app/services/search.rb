# Finding a track or an artist by what someone types, typos included.
#
# Trigrams (pg_trgm): "bohemian" is "boh", "ohe", "hem", ... and a typo like
# "bohemain" still shares most of them. word_similarity matches the typed
# text against the best part of a longer title, so "rhapsody" finds
# "Bohemian Rhapsody". The GIN indexes make both fast without a search
# engine; past a few million tracks, or to rank by what this listener plays,
# it becomes a search cluster (the Autocomplete app covers as-you-type).
#
# Among equally good matches the popular one wins: most people typing "hello"
# want the song everybody plays. Only among equally good ones: an additive
# bonus let a track played 30 times beat the exact title typed with a typo.
module Search
  LIMIT = 20
  # Below this the "match" is mostly noise.
  THRESHOLD = 0.4

  module_function

  def call(query, limit: LIMIT)
    q = query.to_s.squish
    raise AppError.new("invalid", "q is 2 to 100 characters", :unprocessable_entity) unless q.length.between?(2, 100)

    limit = Integer(limit.presence || LIMIT, exception: false)
    raise AppError.new("invalid", "limit is 1 to #{LIMIT}", :unprocessable_entity) unless limit&.between?(1, LIMIT)

    Track.transaction do
      # The <% operator (which the index serves) has its own threshold, 0.6 by
      # default: too strict for a typo in a short query. Only for this transaction.
      Track.connection.execute("SELECT set_config('pg_trgm.word_similarity_threshold', '#{THRESHOLD}', true)")
      { tracks: tracks(q, limit), artists: artists(q, limit) }
    end
  end

  def tracks(q, limit)
    ids = Track.connection.select_values(Track.sanitize_sql([ <<~SQL, { q:, prefix: "#{Track.sanitize_sql_like(q)}%", threshold: THRESHOLD, limit: } ]))
      SELECT t.id
      FROM tracks t JOIN artists a ON a.id = t.artist_id
      WHERE (:q <% t.title OR :q <% a.name OR t.title ILIKE :prefix)
        AND greatest(word_similarity(:q, t.title), word_similarity(:q, a.name)) >= :threshold
      -- Popularity multiplies the text score, it doesn't add to it: a closer
      -- match wins unless the other track is played far more (x10 is +7%).
      ORDER BY greatest(word_similarity(:q, t.title), 0.8 * word_similarity(:q, a.name))
               * (1 + 0.03 * ln(1 + t.popularity)) DESC, t.id
      LIMIT :limit
    SQL
    by_id = Track.includes(:artist).where(id: ids).index_by(&:id)
    ids.map { |id| by_id.fetch(id).as_json }
  end

  def artists(q, limit)
    Artist.where("? <% name", q)
          .select("artists.*, word_similarity(#{Artist.connection.quote(q)}, name) AS score")
          .order(Arel.sql("score DESC, id")).limit(limit)
          .map { |artist| { id: artist.id, name: artist.name, genre: artist.genre } }
  end
end
