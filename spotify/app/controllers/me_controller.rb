class MeController < ApplicationController
  before_action :authenticate_listener!

  def show
    month = Time.current.beginning_of_month
    streams = current_user.plays.where(started_at: month.., ms_played: Play::STREAM_MS..).count
    render json: { id: current_user.id, name: current_user.name, genres: current_user.genres, streams_this_month: streams }
  end

  # One read of rows written by the weekly build. A listener who signed up
  # after it ran gets what is popular in the genres they picked.
  def discover_weekly
    run = RecommendationRun.published
    return render(json: { week: nil, tracks: [] }) unless run

    entries = DiscoverWeeklyEntry.where(week: run.week, user_id: current_user.id).order(:position).to_a
    # The build took everybody who signed up before the week began; an empty
    # list for one of them is the answer (they have heard all we'd suggest).
    if current_user.created_at >= run.week.to_time(:utc)
      entries = Recommender.for_new_listener(current_user, run.week).map { |row| DiscoverWeeklyEntry.new(row) }
    end
    tracks = Track.includes(:artist).where(id: entries.map(&:track_id)).index_by(&:id)
    render json: {
      week: run.week.iso8601,
      tracks: entries.map { |entry| tracks.fetch(entry.track_id).as_json.merge(because: entry.because) }
    }
  end
end
