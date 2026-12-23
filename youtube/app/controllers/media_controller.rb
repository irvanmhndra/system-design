# The video's files, behind signed links. In production a CDN serves these and
# asks this origin only for what it hasn't cached; the signature check needs no
# database, so the edge can do it.
class MediaController < ActionController::API
  before_action :verify!

  # Rendered per request: it lists the renditions that are ready now, so a
  # player that comes back later gets the HD ones too.
  def master
    video = Video.find_by(id: params[:video_id], state: "ready") or return head(:not_found)
    send_playlist(Playlist.master(video.renditions.ready.order(:height), query), max_age: 10)
  end

  def playlist
    rendition = Rendition.joins(:video).find_by(video_id: params[:video_id], name: params[:rendition], state: "ready", videos: { state: "ready" })
    return head(:not_found) unless rendition

    send_playlist(Playlist.media(rendition.segments.order(:index), query), max_age: 3600)
  end

  # Never changes once written: cacheable forever.
  def segment = file(File.join(Media.video_dir(params[:video_id].to_i), params[:rendition], params[:segment]), "video/mp2t")

  def thumbnail = file(File.join(Media.video_dir(params[:video_id].to_i), "thumbnail.jpg"), "image/jpeg")

  private

  def verify!
    head :forbidden unless MediaUrl.valid?(params[:video_id], params[:exp], params[:sig])
  end

  def query = "exp=#{params[:exp]}&sig=#{params[:sig]}"

  def send_playlist(body, max_age:)
    response.headers["Cache-Control"] = "public, max-age=#{max_age}"
    render plain: body, content_type: "application/vnd.apple.mpegurl"
  end

  # The route allows only names like 720p and seg_00042.ts: no way out of the directory.
  def file(path, type)
    return head(:not_found) unless (params[:rendition].nil? || params[:rendition] == "audio" || Media.rendition(params[:rendition])) && File.file?(path)

    response.headers["Cache-Control"] = "public, max-age=31536000, immutable"
    send_file path, type:, disposition: "inline"
  end
end
