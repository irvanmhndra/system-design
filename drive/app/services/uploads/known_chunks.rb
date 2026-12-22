module Uploads
  # The chunks this user doesn't have to send.
  #
  # Tempting: skip every chunk the service has, whoever uploaded it. But then a
  # hash is as good as the file: tell the API "I'm uploading a file with hash X",
  # hear "no need, we have it", and download a file you never had. People did
  # exactly that to Dropbox in 2011 ("Dropship").
  #
  # So a chunk counts only if this user already sent its bytes once, or can
  # already read them in the file they're replacing. Anyone else's chunk has to
  # be sent; it's still stored once (Promote).
  module KnownChunks
    def self.for(user:, node:, shas:)
      sent = UserChunk.where(user_id: user.id).select(:chunk_sha)
      known = Chunk.available.where(sha256: shas)
      scope = known.where(sha256: sent)
      if node
        readable = VersionChunk.joins(:file_version).where(file_versions: { node_id: node.id }).select(:chunk_sha)
        scope = scope.or(known.where(sha256: readable))
      end
      scope.pluck(:sha256).to_set
    end
  end
end
