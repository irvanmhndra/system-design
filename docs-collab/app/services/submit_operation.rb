# Puts a change into the one official order.
#
# The client says "I made this on revision 7". If the document is at 9 by now,
# the change is moved past 8 and 9 first. Clients do the same on their side with
# the changes of others, and everybody ends up with the same text.
module SubmitOperation
  MAX_BEHIND = 2000    # revisions
  MAX_LENGTH = 500_000 # characters

  def self.call(document:, user:, client_id:, seq:, base_revision:, ops:)
    Ot.check!(ops)
    operation, created = Document.transaction do
      # One writer at a time per document. That gives the order, and revisions
      # without gaps. Documents don't wait for each other.
      locked = Document.lock.find(document.id)

      # The answer got lost and the client sent it again.
      existing = Operation.find_by(document_id: locked.id, client_id:, seq:)
      next [ existing, false ] if existing

      [ append(locked, user:, client_id:, seq:, ops: catch_up(locked, base_revision, Ot.build(ops))), true ]
    end
    operation.announce if created # after the commit, so whoever hears it can also read it
    operation
  rescue Ot::Invalid => e
    raise AppError.new("invalid_operation", e.message, :unprocessable_content)
  end

  def self.catch_up(document, base_revision, ops)
    behind = document.revision - base_revision
    raise AppError.new("invalid_operation", "revision #{base_revision} doesn't exist yet", :unprocessable_content) if behind.negative?
    # Offline for a week. Transforming past 100,000 changes would block everyone.
    raise AppError.new("too_far_behind", "too much has changed, load the document again", :conflict) if behind > MAX_BEHIND

    Operation.where(document_id: document.id, revision: (base_revision + 1)..).order(:revision).pluck(:ops)
             .reduce(ops) { |mine, theirs| Ot.transform(theirs, mine).last }
  end
  private_class_method :catch_up

  def self.append(document, user:, client_id:, seq:, ops:)
    content = Ot.apply(document.content, ops)
    raise AppError.new("too_long", "a document has at most #{MAX_LENGTH} characters", :unprocessable_content) if content.length > MAX_LENGTH

    document.update!(content:, revision: document.revision + 1)
    Snapshot.create!(document_id: document.id, revision: document.revision, content:) if (document.revision % Snapshot::EVERY).zero?
    Operation.create!(document:, revision: document.revision, user:, client_id:, seq:, ops:)
  end
  private_class_method :append
end
