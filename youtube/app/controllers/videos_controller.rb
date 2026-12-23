class VideosController < ApplicationController
  UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

  skip_before_action :authenticate!, only: %i[index show play view channel]
  before_action :authenticate_if_present!, only: %i[index show play view channel]

  def index
    videos, cursor = page(Video.where(state: "ready", visibility: "public").includes(:user))
    render json: { videos: videos.map { |video| summary(video) }, next_cursor: cursor }
  end

  # Public videos of a channel; its owner sees all of them, also unfinished ones.
  def channel
    user = User.find(params[:id])
    scope = user.videos.includes(:user)
    scope = current_user&.id == user.id ? scope.where.not(state: "deleted") : scope.where(state: "ready", visibility: "public")
    videos, cursor = page(scope)
    render json: { videos: videos.map { |video| summary(video) }, next_cursor: cursor }
  end

  def show = render(json: detail(Video.find_visible!(params[:id], current_user)))

  def update
    video = Video.find_owned!(params[:id], current_user)
    video.title = string_param(:title, max: 100, required: true).strip if params.key?(:title)
    video.description = string_param(:description, max: 5000, required: true) if params.key?(:description)
    if params.key?(:visibility)
      invalid!("visibility must be one of #{Video::VISIBILITIES.join(', ')}") unless Video::VISIBILITIES.include?(params[:visibility])
      video.visibility = params[:visibility]
    end
    video.save ? render(json: detail(video)) : invalid!(video.errors.full_messages.to_sentence)
  end

  # Gone at once for viewers; the files go a little later.
  def destroy
    video = Video.find_owned!(params[:id], current_user)
    Video.transaction do
      video.update!(state: "deleted")
      TaskQueue.cancel(video.tasks)
      Task.create!(video:, kind: "purge", state: "ready", run_after: Media.settings.lease_seconds.seconds.from_now)
    end
    head :no_content
  end

  # Links for the player, valid for an hour.
  def play
    video = Video.find_by(id: params[:id])
    raise ActiveRecord::RecordNotFound unless video&.visible_to?(current_user)
    raise AppError.new("not_ready", "the video is #{video.state}", :conflict) unless video.watchable_by?(current_user)

    render json: {
      master_url: MediaUrl.master(video), thumbnail_url: MediaUrl.thumbnail(video),
      expires_at: Time.at(Time.now.to_i + Media.settings.url_seconds).utc.iso8601,
      renditions: video.renditions.pictures.ready.order(:height).pluck(:name)
    }
  end

  # The player sends this after a few seconds of playing. One per session and
  # hour; the count reaches the video within seconds.
  def view
    video = Video.find_by(id: params[:id])
    raise ActiveRecord::RecordNotFound unless video&.watchable_by?(current_user)

    session_id = params[:session_id]
    invalid!("session_id must be a UUID") unless session_id.is_a?(String) && session_id.match?(UUID)

    render json: { counted: ViewCounter.record(video, session_id.downcase) }, status: :accepted
  end

  private

  def summary(video)
    { id: video.id, title: video.title, visibility: video.visibility, state: video.state, channel: { id: video.user.id, name: video.user.name },
      duration_seconds: video.duration_ms && (video.duration_ms / 1000.0).round(1), view_count: video.view_count,
      thumbnail_url: video.state == "ready" ? MediaUrl.thumbnail(video) : nil,
      published_at: video.published_at&.iso8601, created_at: video.created_at.iso8601 }
  end

  def detail(video)
    view = summary(video).merge(
      description: video.description,
      has_audio: video.has_audio,
      renditions: video.renditions.pictures.order(:height).map { |r| { name: r.name, width: r.width, height: r.height, state: r.state } }
    )
    return view unless video.owned_by?(current_user)

    counts = video.tasks.where.not(kind: "purge").group(:state).count
    view.merge(error: video.error, processing: { tasks_done: counts.fetch("done", 0), tasks_total: counts.values.sum })
  end
end
