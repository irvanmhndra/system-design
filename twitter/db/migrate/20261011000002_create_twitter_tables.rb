class CreateTwitterTables < ActiveRecord::Migration[8.1]
  def change
    create_table :users do |t|
      t.string :handle, null: false
      t.string :name, null: false
      t.string :api_token_digest, null: false # we store a hash, never the token itself
      # Denormalized counters: profile pages read them on every view, so we keep
      # them on the row instead of COUNT(*) over follows/tweets each time.
      t.integer :followers_count, null: false, default: 0
      t.integer :following_count, null: false, default: 0
      t.integer :tweets_count, null: false, default: 0
      t.timestamps
    end
    add_index :users, :handle, unique: true
    add_index :users, :api_token_digest, unique: true

    # id is a Snowflake (time-ordered 64-bit), generated in the app — see lib/snowflake.rb.
    create_table :tweets, id: false do |t|
      t.bigint :id, primary_key: true
      t.references :user, null: false, foreign_key: true, index: false
      t.string :body, null: false, limit: 280
      t.integer :likes_count, null: false, default: 0
      t.datetime :created_at, null: false
    end
    # "This user's tweets, newest first" — the user timeline and the timeline rebuild.
    add_index :tweets, %i[user_id id], order: { id: :desc }

    create_table :follows do |t|
      t.references :follower, null: false, foreign_key: { to_table: :users }, index: false
      t.references :followee, null: false, foreign_key: { to_table: :users }
      t.datetime :created_at, null: false
    end
    add_index :follows, %i[follower_id followee_id], unique: true # follow twice = one row
    add_check_constraint :follows, "follower_id <> followee_id", name: "follows_not_self"

    create_table :likes do |t|
      t.references :user, null: false, foreign_key: true, index: false
      t.references :tweet, null: false, foreign_key: { on_delete: :cascade }
      t.datetime :created_at, null: false
    end
    add_index :likes, %i[user_id tweet_id], unique: true # like twice = one row
  end
end
