# Webhooks from the provider. They come twice, late, in any order, and sometimes
# before the answer to the call that caused them.
module ProviderEvents
  def self.receive(event)
    uid, data = event.values_at("id", "data")
    valid = uid.is_a?(String) && data.is_a?(Hash) && data["key"].is_a?(String) && %w[succeeded declined].include?(data["status"])
    raise AppError.new("invalid", "not an event", :unprocessable_entity) unless valid

    # The event and what it changes are one transaction. If this fails halfway the
    # event is unknown again, and the provider will repeat it.
    ProviderEvent.transaction do
      next if ProviderEvent.insert_all([ { uid:, payload: event } ], returning: :uid).rows.empty?

      operation = Operation.find_by(uid: data["key"])
      next Discrepancy.record("unknown_operation", data["key"], "the provider reports #{data.slice('kind', 'status', 'amount').to_json}, we never asked for it") unless operation

      succeeded = data["status"] == "succeeded"
      Settle.call(operation.id, ProviderClient::Result.new(outcome: succeeded ? :succeeded : :failed, ref: data["id"], code: succeeded ? nil : data["code"] || "declined"))
    end
  end
end
