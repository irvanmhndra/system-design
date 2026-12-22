class AddIdempotencyKeyToIssues < ActiveRecord::Migration[8.1]
  def change
    # Set from the Idempotency-Key header on create. The fingerprint is a hash
    # of the request, to tell "the same request again" from "a different
    # request that reused the key".
    add_column :issues, :idempotency_key, :string
    add_column :issues, :request_fingerprint, :string

    # Scoped to the reporter: one user's key can't collide with, or reveal,
    # another user's issue. Partial, so issues created without a key don't count.
    add_index :issues, [ :project_id, :reporter_id, :idempotency_key ], unique: true,
              where: "idempotency_key IS NOT NULL", name: "index_issues_idempotency"
    add_check_constraint :issues, "char_length(idempotency_key) BETWEEN 1 AND 255", name: "issues_idempotency_key_length"
  end
end
