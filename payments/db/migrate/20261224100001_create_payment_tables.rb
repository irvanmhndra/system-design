class CreatePaymentTables < ActiveRecord::Migration[8.1]
  def up
    create_table :merchants do |t|
      t.text :uid, null: false, index: { unique: true }
      t.text :name, null: false
      t.text :api_key_digest, null: false, index: { unique: true }
      t.text :webhook_url
      t.integer :fee_bps, null: false, default: 290 # hundredths of a percent
      t.bigint :fee_fixed, null: false, default: 30
      t.datetime :created_at, null: false, default: -> { "now()" }
    end

    create_table :payments do |t|
      t.text :uid, null: false, index: { unique: true }
      t.references :merchant, null: false, index: false, foreign_key: true
      t.text :status, null: false, default: "processing"
      t.bigint :amount, null: false # in the smallest unit of the currency, never a float
      t.bigint :captured_amount, null: false, default: 0
      t.bigint :refunded_amount, null: false, default: 0
      t.bigint :fee, null: false, default: 0
      t.text :currency, null: false
      t.text :source, null: false # the provider's token for a card; the card itself never comes here
      t.text :description
      t.text :provider_ref
      t.text :failure_code
      t.integer :version, null: false, default: 1
      t.datetime :available_at # when the merchant may have the money
      t.datetime :released_at
      t.datetime :created_at, null: false, default: -> { "now()" }
      t.index %i[merchant_id id]
      t.index :available_at, where: "available_at IS NOT NULL AND released_at IS NULL"
      t.check_constraint "status IN ('processing', 'authorized', 'captured', 'canceled', 'failed')", name: "payments_status"
      t.check_constraint "amount > 0 AND captured_amount BETWEEN 0 AND amount AND refunded_amount BETWEEN 0 AND captured_amount", name: "payments_amounts"
    end

    # Everything we ask the provider for. The uid is also the idempotency key there.
    create_table :operations do |t|
      t.text :uid, null: false, index: { unique: true }
      t.references :merchant, null: false, index: false, foreign_key: true
      t.references :payment, foreign_key: true
      t.text :kind, null: false
      t.text :status, null: false, default: "pending"
      t.bigint :amount, null: false
      t.text :currency, null: false
      t.text :provider_ref
      t.text :failure_code
      t.integer :attempts, null: false, default: 0
      t.datetime :next_attempt_at # nil while pending: a person has to look
      t.text :last_error
      t.datetime :finished_at
      t.datetime :settled_at # seen in a settlement report
      t.datetime :created_at, null: false, default: -> { "now()" }
      t.index %i[merchant_id kind id]
      t.index :next_attempt_at, where: "status = 'pending'"
      t.index :finished_at, where: "status = 'succeeded' AND settled_at IS NULL AND kind IN ('charge', 'capture', 'refund')", name: "operations_unsettled"
      # A payment is charged, captured or voided by one operation at a time.
      t.index :payment_id, unique: true, where: "status = 'pending' AND kind IN ('charge', 'authorize', 'capture', 'void')", name: "operations_one_at_a_time"
      t.check_constraint "kind IN ('charge', 'authorize', 'capture', 'void', 'refund', 'payout')", name: "operations_kind"
      t.check_constraint "status IN ('pending', 'succeeded', 'failed')", name: "operations_status"
      t.check_constraint "amount > 0", name: "operations_amount"
      t.check_constraint "(kind = 'payout') = (payment_id IS NULL)", name: "operations_payment"
    end

    create_table :idempotency_keys, primary_key: %i[merchant_id key] do |t|
      t.references :merchant, null: false, index: false, foreign_key: true
      t.text :key, null: false
      t.text :fingerprint, null: false
      t.references :operation, index: false, foreign_key: true
      t.datetime :created_at, null: false, default: -> { "now()" }, index: true
    end

    # merchant_id is nil for our own accounts.
    create_table :accounts do |t|
      t.references :merchant, index: false, foreign_key: true
      t.text :kind, null: false
      t.text :currency, null: false
      t.bigint :balance # only for merchants' accounts; see Ledger
      t.index %i[merchant_id kind currency], unique: true, nulls_not_distinct: true
      t.check_constraint "(merchant_id IS NULL) = (balance IS NULL)", name: "accounts_balance"
    end

    create_table :entries do |t|
      t.text :kind, null: false
      t.text :reference, null: false # what happened; the same thing can't be booked twice
      t.datetime :created_at, null: false, default: -> { "now()" }
      t.index %i[kind reference], unique: true
    end

    create_table :postings do |t|
      t.references :entry, null: false, foreign_key: true
      t.references :account, null: false, foreign_key: true
      t.bigint :amount, null: false # debit is positive, credit negative
      t.check_constraint "amount <> 0", name: "postings_amount"
    end

    # The rules of the ledger hold for everybody, also for a bug and for psql.
    execute <<~SQL
      CREATE FUNCTION entry_must_balance() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF EXISTS (SELECT 1 FROM postings p JOIN accounts a ON a.id = p.account_id WHERE p.entry_id = NEW.entry_id
                   GROUP BY a.currency HAVING SUM(p.amount) <> 0) THEN
          RAISE EXCEPTION 'entry % does not balance', NEW.entry_id USING ERRCODE = 'check_violation';
        END IF;
        RETURN NULL;
      END $$;
      -- At the end of the transaction, when all postings of the entry are there.
      CREATE CONSTRAINT TRIGGER postings_balance AFTER INSERT ON postings
        DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION entry_must_balance();

      CREATE FUNCTION ledger_is_append_only() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'the ledger is append-only: book a correction' USING ERRCODE = 'check_violation';
      END $$;
      CREATE TRIGGER entries_append_only BEFORE UPDATE OR DELETE ON entries FOR EACH ROW EXECUTE FUNCTION ledger_is_append_only();
      CREATE TRIGGER postings_append_only BEFORE UPDATE OR DELETE ON postings FOR EACH ROW EXECUTE FUNCTION ledger_is_append_only();
    SQL

    # What the provider told us, each message once.
    create_table :provider_events, id: false do |t|
      t.text :uid, null: false, primary_key: true
      t.jsonb :payload, null: false
      t.datetime :created_at, null: false, default: -> { "now()" }
    end

    # What we tell the merchants: written with the change itself, sent later.
    create_table :events do |t|
      t.text :uid, null: false, index: { unique: true }
      t.references :merchant, null: false, index: false, foreign_key: true
      t.text :kind, null: false
      t.jsonb :payload, null: false
      t.text :delivery, null: false, default: "pending" # none: the merchant had no address
      t.integer :attempts, null: false, default: 0
      t.datetime :next_attempt_at
      t.text :last_error
      t.datetime :created_at, null: false, default: -> { "now()" }
      t.index %i[merchant_id id]
      t.index :next_attempt_at, where: "delivery = 'pending'"
      t.check_constraint "delivery IN ('none', 'pending', 'delivered', 'dead')", name: "events_delivery"
    end

    create_table :settlement_reports do |t|
      t.text :uid, null: false, index: { unique: true }
      t.datetime :closed_at, null: false
      t.integer :line_count, null: false
      t.datetime :completed_at
      t.datetime :created_at, null: false, default: -> { "now()" }
    end

    create_table :settlement_lines, primary_key: %i[report_id line_no] do |t|
      t.references :report, null: false, index: false, foreign_key: { to_table: :settlement_reports }
      t.integer :line_no, null: false
      t.jsonb :line, null: false
      t.text :outcome, null: false
    end

    create_table :discrepancies do |t|
      t.text :kind, null: false
      t.text :reference, null: false
      t.text :details, null: false
      t.datetime :resolved_at
      t.text :note
      t.datetime :created_at, null: false, default: -> { "now()" }
      t.index %i[kind reference], unique: true
    end
  end

  def down
    drop_table :discrepancies
    drop_table :settlement_lines
    drop_table :settlement_reports
    drop_table :events
    drop_table :provider_events
    drop_table :postings
    drop_table :entries
    execute "DROP FUNCTION entry_must_balance(); DROP FUNCTION ledger_is_append_only();"
    drop_table :accounts
    drop_table :idempotency_keys
    drop_table :operations
    drop_table :payments
    drop_table :merchants
  end
end
