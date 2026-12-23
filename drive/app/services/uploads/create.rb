module Uploads
  # Step 1 of an upload: the client says which chunks the file is made of, and
  # learns which of them it has to send. No file bytes come through here.
  module Create
    MAX_CHUNKS = 2560 # 10 GiB in 4 MiB chunks
    IDEMPOTENCY_INDEX = "index_uploads_idempotency"

    # Returns [upload, created?]
    def self.call(user:, chunks:, parent_id: nil, name: nil, node_id: nil, base_version: nil, on_conflict: "fail", idempotency_key: nil)
      manifest = parse(chunks)
      attrs = target(user, parent_id:, name:, node_id:, base_version:)
      attrs.merge!(manifest:, on_conflict:)
      fingerprint = Digest::SHA256.hexdigest(attrs.to_json)
      if (existing = find(user, idempotency_key))
        return [ replay(existing, fingerprint), false ]
      end

      owner_id = Node.where(id: attrs[:node_id] || attrs[:parent_id]).pick(:owner_id)
      Quota.precheck!(owner_id, manifest.sum { |chunk| chunk[:size] })

      upload = Upload.create!(user:, idempotency_key:, request_fingerprint: fingerprint, expires_at: Upload::TTL.from_now, **attrs)
      protect_known_chunks(upload)
      [ upload, true ]
    rescue ActiveRecord::RecordNotUnique => e
      raise unless e.message.include?(IDEMPOTENCY_INDEX)

      # The same request got here at the same moment and won.
      [ replay(find(user, idempotency_key), fingerprint), false ]
    end

    def self.parse(chunks)
      valid = chunks.is_a?(Array) && chunks.size <= MAX_CHUNKS && chunks.all? do |chunk|
        chunk.respond_to?(:key?) && chunk[:sha256].is_a?(String) && chunk[:sha256].match?(/\A[0-9a-f]{64}\z/) &&
          chunk[:size].is_a?(Integer) && chunk[:size].between?(1, Chunk::MAX_SIZE)
      end
      return chunks.map { |chunk| { sha256: chunk[:sha256], size: chunk[:size] } } if valid

      raise AppError.new("invalid_chunks", "chunks must be a list of at most #{MAX_CHUNKS} {sha256, size}, " \
                                           "each 1 to #{Chunk::MAX_SIZE} bytes", :unprocessable_content)
    end
    private_class_method :parse

    def self.target(user, parent_id:, name:, node_id:, base_version:)
      if node_id
        node = Access.node!(user, node_id, needs: "editor")
        raise AppError.new("not_a_file", "only files have versions", :unprocessable_content) unless node.file?
        return { node_id: node.id, base_version: } if base_version.is_a?(Integer) && base_version.between?(0, 2**31 - 1)

        raise AppError.new("base_version_required", "say which version you edited (base_version)", :unprocessable_content)
      else
        parent = Nodes::Folder.find!(user, parent_id || "root")
        file = Node.new(owner_id: parent.owner_id, parent_id: parent.id, kind: "file", name:)
        file.validate!
        { parent_id: parent.id, name: file.name }
      end
    end
    private_class_method :target

    def self.find(user, key) = key && Upload.find_by(user:, idempotency_key: key)
    private_class_method :find

    def self.replay(upload, fingerprint)
      return upload if upload.request_fingerprint == fingerprint

      raise AppError.new("idempotency_key_reused", "this Idempotency-Key was used for a different upload", :conflict)
    end
    private_class_method :replay

    # We're about to tell the client "don't send these". Touching them keeps
    # garbage collection away while the upload is open.
    def self.protect_known_chunks(upload)
      known = KnownChunks.for(user: upload.user, node: upload.node, shas: upload.shas)
      Chunk.transaction do
        ids = Chunk.available.where(sha256: known.to_a).order(:sha256).lock.pluck(:sha256)
        Chunk.where(sha256: ids).update_all([ "touched_at = ?", Time.current ])
      end
    end
    private_class_method :protect_known_chunks
  end
end
