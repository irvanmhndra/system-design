# Signed links to a video's files, like a CDN's signed URLs: anyone with the link
# may fetch the files of that one video until it expires. Checking a link needs
# only the secret, no database, so an edge server could do it.
#
# The price: a video made private keeps playing for whoever already has a link,
# until the link expires.
module MediaUrl
  module_function

  def secret = Rails.application.key_generator.generate_key("media urls", 32)

  def sign(video_id, expires) = OpenSSL::HMAC.hexdigest("SHA256", secret, "#{video_id}:#{expires}")[0, 32]

  def query(video_id, expires = Time.now.to_i + Media.settings.url_seconds) = "exp=#{expires}&sig=#{sign(video_id, expires)}"

  def valid?(video_id, expires, signature)
    return false unless expires.is_a?(String) && expires.match?(/\A\d{1,12}\z/) && signature.is_a?(String)
    return false if expires.to_i < Time.now.to_i

    ActiveSupport::SecurityUtils.secure_compare(sign(video_id.to_i, expires.to_i), signature)
  end

  def master(video) = "/media/#{video.id}/master.m3u8?#{query(video.id)}"
  def thumbnail(video) = "/media/#{video.id}/thumbnail.jpg?#{query(video.id)}"
end
