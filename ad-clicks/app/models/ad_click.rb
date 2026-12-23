class AdClick < ApplicationRecord
  self.primary_key = %i[ad_id window_start country]

  # Adds counts: { [ad_id, window_start_ms, country] => [clicks, late_clicks] }.
  #
  # Several partitions add to the same rows at the same time. Each statement locks
  # its rows in the same order (sorted), so two of them can never wait for each
  # other in a circle.
  def self.add(rows)
    return if rows.empty?

    columns = rows.map { |(ad, start, country), (clicks, late)| [ ad, start, country, clicks, late ] }.transpose
    raise ArgumentError, "bad country" unless columns[2].all? { |country| country.match?(/\A[A-Z]{2}\z/) }

    connection.exec_update(<<~SQL, "AdClick add", columns.map { |values| "{#{values.join(',')}}" })
      INSERT INTO ad_clicks (ad_id, window_start, country, clicks, late_clicks, updated_at)
      SELECT ad, to_timestamp(start / 1000.0), country, clicks, late, now()
      FROM unnest($1::bigint[], $2::bigint[], $3::text[], $4::bigint[], $5::bigint[]) AS r(ad, start, country, clicks, late)
      ORDER BY ad, start, country
      ON CONFLICT (ad_id, window_start, country) DO UPDATE
        SET clicks = ad_clicks.clicks + EXCLUDED.clicks,
            late_clicks = ad_clicks.late_clicks + EXCLUDED.late_clicks,
            updated_at = EXCLUDED.updated_at
    SQL
  end

  # { [ad_id, window_start_ms, country] => clicks } of every row in the range.
  def self.counts(from_ms, to_ms)
    where(window_start: Pipeline.time(from_ms)...Pipeline.time(to_ms))
      .pluck(:ad_id, :window_start, :country, :clicks)
      .to_h { |ad, start, country, clicks| [ [ ad, Pipeline.ms(start), country ], clicks ] }
  end
end
