module Uploads
  # Step 3, after the client sent the chunks: turn them into a file version.
  # The upload id makes this idempotent. Call it twice, even at the same moment,
  # and you get one version and the same answer.
  class Complete
    # Returns [upload, created?]
    def self.call(...) = new(...).call

    def initialize(user:, upload:)
      @user = user
      @upload = upload
    end

    def call
      return [ upload, false ] if upload.completed?

      check_expiry!
      if (missing = upload.missing).any?
        return [ upload, false ] if upload.reload.completed? # a parallel call finished and cleaned up

        raise missing_error(missing.size)
      end

      # Slow part first, before the drive is locked.
      staged = ObjectStore.list(upload.staging_prefix)
      upload.manifest.uniq { |chunk| chunk["sha256"] }.each do |chunk|
        Promote.call(upload, chunk["sha256"], chunk["size"]) if staged.include?(chunk["sha256"])
      end

      created = DriveLock.write(upload.target_id) { commit }
      ObjectStore.delete_prefix(upload.staging_prefix)
      [ upload, created ]
    end

    private

    attr_reader :user, :upload

    def commit
      upload.lock!
      return false if upload.completed?

      check_expiry!
      chunks = pin_chunks
      node = target_node # access is checked again: it may have changed during the upload
      version = AppendVersion.call(node:, author: user, chunks:)
      upload.update!(status: "completed", file_version: version)
      true
    end

    # FOR SHARE: any number of uploads can use the same chunk at once, but
    # garbage collection has to wait until this version is saved.
    def pin_chunks
      sizes = Chunk.available.where(sha256: upload.shas).order(:sha256).lock("FOR SHARE").pluck(:sha256, :size).to_h
      lost = upload.shas.uniq - sizes.keys
      raise missing_error(lost.size) if lost.any?

      upload.shas.map { |sha| [ sha, sizes.fetch(sha) ] } # our sizes, not the client's: they're billed
    end

    def target_node
      return new_file(Nodes::Folder.find!(user, upload.parent_id), upload.name) unless upload.node_id

      node = Access.node!(user, upload.node_id, needs: "editor")
      return node if node.version == upload.base_version

      # Someone saved a newer version after this device last synced. Overwriting
      # it would silently throw their work away.
      parent = Access.of(user, [ node.parent_id ])[node.parent_id]
      unless upload.on_conflict == "copy" && parent&.allows?("editor") # a copy needs somewhere to go
        raise AppError.new("version_conflict", "you edited version #{upload.base_version}, " \
                                               "but the file is now at version #{node.version}", :conflict)
      end
      new_file(Nodes::Folder.find!(user, node.parent_id), node.name, copy: true)
    end

    def new_file(parent, name, copy: false)
      if upload.on_conflict == "copy" && (copy || Node.name_taken?(parent.id, name))
        name = conflicted_name(parent, name)
      end
      Node.ensure_name_free!(parent.id, name)
      Node.create!(owner_id: parent.owner_id, parent_id: parent.id, kind: "file", name:)
    end

    # "notes.txt" -> "notes (budi's conflicted copy 2026-12-22).txt"
    def conflicted_name(parent, name)
      extension = File.extname(name)
      base = File.basename(name, extension)
      (1..).each do |n|
        label = " (#{user.handle}'s conflicted copy #{Date.current}#{" #{n}" if n > 1})"
        candidate = "#{base.first(255 - label.length - extension.length)}#{label}#{extension}"
        return candidate unless Node.name_taken?(parent.id, candidate)
      end
    end

    def check_expiry!
      raise AppError.new("upload_expired", "this upload expired; start a new one", :gone) if upload.expired?
    end

    def missing_error(count)
      AppError.new("chunks_missing", "#{count} chunk(s) haven't arrived; GET the upload to see which", :conflict)
    end
  end
end
