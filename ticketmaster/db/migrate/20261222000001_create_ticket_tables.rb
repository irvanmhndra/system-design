class CreateTicketTables < ActiveRecord::Migration[8.1]
  def change
    create_table :users do |t|
      t.text :handle, null: false, index: { unique: true }
      t.timestamps
    end

    create_table :events do |t|
      t.text :name, null: false
      t.datetime :on_sale_at, null: false
      t.integer :max_per_user, null: false, default: 4
      t.integer :shoppers, null: false, default: 100 # how many people may pick seats at the same time
      t.timestamps
    end

    # One purchase: some seats, held for a few minutes, then paid or given back.
    create_table :orders, id: :uuid do |t|
      t.references :event, null: false, foreign_key: true
      t.references :user, null: false, foreign_key: true
      t.text :status, null: false, default: "pending"
      t.integer :quantity, null: false
      t.integer :total_cents, null: false, default: 0
      t.datetime :expires_at, null: false # pay before this
      t.integer :payment_attempt, null: false, default: 0
      t.datetime :paid_at
      t.timestamps
      # One open order per person per event. Two browser tabs don't get you two.
      t.index [ :event_id, :user_id ], unique: true, where: "status IN ('pending', 'paying')", name: "index_orders_one_open"
      t.index :expires_at, where: "status = 'pending'", name: "index_orders_unpaid"
      t.index :updated_at, where: "status = 'paying'", name: "index_orders_unsettled"
      t.check_constraint "status IN ('pending', 'paying', 'paid', 'expired', 'cancelled')", name: "orders_status"
    end

    # One row per seat per event, made when the event is created. Nothing is
    # ever inserted to sell a seat, so there's no way to sell one twice: the
    # row has room for one order.
    create_table :seats do |t|
      t.references :event, null: false, foreign_key: true, index: false
      t.text :section, null: false
      t.integer :row, null: false
      t.integer :number, null: false
      t.integer :price_cents, null: false
      t.text :status, null: false, default: "available"
      t.references :order, type: :uuid, foreign_key: true
      # held: until when. NULL while the payment is running: such a seat can't expire.
      t.datetime :held_until
      t.index [ :event_id, :section, :row, :number ], unique: true
      t.check_constraint "status IN ('available', 'held', 'sold')", name: "seats_status"
      t.check_constraint "(status = 'available') = (order_id IS NULL)", name: "seats_order"
      t.check_constraint "price_cents > 0", name: "seats_price"
    end

    # The payment company's side. A real one keeps this itself.
    create_table :fake_charges do |t|
      t.text :idempotency_key, null: false, index: { unique: true }
      t.integer :amount_cents, null: false
      t.text :status, null: false # succeeded, declined, voided
      t.datetime :created_at, null: false
    end
  end
end
