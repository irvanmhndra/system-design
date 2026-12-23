# The client sends a key with everything that moves money. Its connection breaks,
# it doesn't know what happened, it asks again with the same key, and gets the
# same payment instead of a second one.
#
# The key is stored in the transaction that creates the operation: there is no
# moment with one and not the other. What is stored is which operation the key
# belongs to, not a copy of the answer, so asking again also tells how it ended.
#
# A refused request (no balance, wrong status) rolls the key back. Nothing
# happened, so it may be tried again later with the same key.
module Idempotency
  FORMAT = /\A[\x21-\x7e]{1,255}\z/

  # The block creates the operation. Returns [operation, was it there before?].
  def self.run(merchant, key, request)
    raise AppError.new("idempotency_key_required", "send an Idempotency-Key header (1 to 255 characters, no spaces)", :bad_request) unless key.to_s.match?(FORMAT)

    fingerprint = Digest::SHA256.hexdigest(JSON.generate(request))
    operation = nil
    Operation.transaction do
      # The same key at the same moment: this insert waits until the other one
      # commits (then the key is taken) or rolls back (then it is free).
      taken = IdempotencyKey.insert_all([ { merchant_id: merchant.id, key:, fingerprint: } ], unique_by: %i[merchant_id key]).rows.empty?
      next if taken

      operation = yield
      IdempotencyKey.where(merchant_id: merchant.id, key:).update_all(operation_id: operation.id)
    end
    return [ operation, false ] if operation

    known = IdempotencyKey.find_by!(merchant_id: merchant.id, key:)
    if known.fingerprint != fingerprint
      raise AppError.new("idempotency_key_reused", "this Idempotency-Key was used for a different request", :unprocessable_entity)
    end

    [ known.operation, true ]
  end
end
