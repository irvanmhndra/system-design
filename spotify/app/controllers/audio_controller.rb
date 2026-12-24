# Serves the audio files, as a CDN edge would: it checks the signature, not
# who is asking, and answers Range requests.
class AudioController < ApplicationController
  KEY = %r{\A\d+/\d+-\h{8}\.opus\z}

  def show
    key = "#{params[:track_id]}/#{params[:file]}"
    unless key.match?(KEY) && Audio.valid?(key, params[:exp], params[:sig])
      return render_error("forbidden", "the link is invalid or has expired", :forbidden)
    end

    path = Audio.path(key)
    return render_error("not_found", "resource not found", :not_found) unless path.file?

    size = path.size
    response.headers["Accept-Ranges"] = "bytes"
    # The key never points at other bytes, so a cache may keep it for good.
    response.headers["Cache-Control"] = "public, max-age=31536000, immutable"
    range = request.headers["Range"]
    return send_data(File.binread(path), type: "audio/ogg", disposition: "inline") if range.blank?

    first, last = byte_range(range, size)
    unless first
      response.headers["Content-Range"] = "bytes */#{size}"
      return head(:range_not_satisfiable)
    end

    response.headers["Content-Range"] = "bytes #{first}-#{last}/#{size}"
    send_data(File.binread(path, last - first + 1, first), type: "audio/ogg", disposition: "inline", status: :partial_content)
  end

  private

  # One range only ("bytes=0-1023", "bytes=1024-", "bytes=-500"): what players send.
  def byte_range(header, size)
    match = header.match(/\Abytes=(\d*)-(\d*)\z/) or return
    from, to = match[1], match[2]
    return if from.empty? && to.empty?

    if from.empty?
      length = to.to_i
      return if length.zero?

      first = [ size - length, 0 ].max
      last = size - 1
    else
      first = from.to_i
      last = to.empty? ? size - 1 : [ to.to_i, size - 1 ].min
    end
    return if first >= size || first > last

    [ first, last ]
  end
end
