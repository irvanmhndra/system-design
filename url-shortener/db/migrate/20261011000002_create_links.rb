class CreateLinks < ActiveRecord::Migration[8.1]
  def change
    create_table :links do |t|
      # The UNIQUE index on code is the real guarantee that one code never
      # points to two URLs — no matter how many servers create links at once.
      t.string :code, null: false, index: { unique: true }
      t.text :long_url, null: false
      t.datetime :expires_at
      t.timestamps
    end

    # Clicks are aggregated per code per day (not one row per click).
    create_table :daily_clicks do |t|
      t.string :code, null: false
      t.date :day, null: false
      t.bigint :clicks, null: false, default: 0
      t.index [ :code, :day ], unique: true
    end
  end
end
