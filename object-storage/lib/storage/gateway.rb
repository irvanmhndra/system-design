module Storage
  # What clients see. Has no state, so there can be many.
  class Gateway
    STRIPE = 4 * 1024 * 1024
    MOST_KEY = 1024

    attr_reader :catalog, :shards

    def initialize(catalog, shards, stripe: STRIPE)
      @catalog, @shards, @stripe = catalog, shards, stripe
    end

    def put(bucket, key, io, type: "application/octet-stream")
      name(bucket, key)
      blob, size, etag = write(io)
      catalog.publish(bucket, key, blob, size, etag, type)
      etag
    rescue StandardError
      catalog.give_up(blob) if blob
      raise
    end

    def head(bucket, key) = catalog.find(bucket, key) || raise(NotFound, "#{bucket}/#{key}")

    # Yields the bytes, stripe by stripe. Only the stripes that `range` touches are read.
    def read(object, range: nil)
      range ||= 0..object.size - 1
      position = 0
      catalog.stripes(object.blobs).each do |stripe|
        first, last = [ range.begin - position, 0 ].max, [ range.end - position, stripe.size - 1 ].min
        yield shards.read(stripe).byteslice(first..last) if first <= last
        position += stripe.size
      end
    end

    def get(bucket, key, **) = enum_for(:read, head(bucket, key), **).to_a.join

    def delete(bucket, key) = catalog.remove(bucket, key)

    def list(bucket, **) = catalog.list_keys(bucket, **)

    def start_upload(bucket, key, type: "application/octet-stream")
      name(bucket, key)
      catalog.start_upload(bucket, key, type)
    end

    def put_part(upload, number, io)
      raise Invalid, "parts are 1 to 10000" unless number.between?(1, 10_000)

      catalog.upload(upload)
      blob, size, etag = write(io)
      catalog.add_part(upload, number, blob, size, etag)
      etag
    rescue StandardError
      catalog.give_up(blob) if blob
      raise
    end

    def complete(upload, parts) = catalog.complete(upload, parts)
    def abort(upload) = catalog.abort(upload)

    private

    def name(bucket, key)
      raise Invalid, "a bucket is 3 to 63 lower case letters, digits or -" unless bucket.match?(/\A[a-z0-9][a-z0-9-]{2,62}\z/)
      raise Invalid, "a key is 1 to #{MOST_KEY} bytes" unless key.bytesize.between?(1, MOST_KEY) && key.valid_encoding? && !key.include?("\0")
    end

    def write(io)
      blob, size, number, digest = catalog.start_blob, 0, 0, Digest::MD5.new
      while (bytes = io.read(@stripe)) && !bytes.empty?
        ids, names = shards.new_ids, shards.choose
        catalog.add_stripe(blob, number, bytes.bytesize, ids, names)
        shards.write(bytes, ids, names)
        digest << bytes
        size += bytes.bytesize
        number += 1
      end
      [ blob, size, digest.hexdigest ]
    rescue StandardError
      catalog.give_up(blob) if blob
      raise
    end
  end
end
