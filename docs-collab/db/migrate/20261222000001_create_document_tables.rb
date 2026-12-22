class CreateDocumentTables < ActiveRecord::Migration[8.1]
  def change
    create_table :users do |t|
      t.text :handle, null: false, index: { unique: true }
      t.timestamps
    end

    # `content` is what you get by applying all operations in order. It's stored
    # so that opening a document doesn't mean replaying its whole life.
    create_table :documents do |t|
      t.references :owner, null: false, foreign_key: { to_table: :users }
      t.text :title, null: false
      t.text :content, null: false, default: ""
      t.integer :revision, null: false, default: 0
      t.timestamps
    end

    create_table :shares, primary_key: [ :document_id, :user_id ] do |t|
      t.references :document, null: false, foreign_key: true, index: false
      t.references :user, null: false, foreign_key: true
      t.text :role, null: false
      t.check_constraint "role IN ('viewer', 'editor')", name: "shares_role"
    end

    # Every change ever, in the one order everybody agrees on.
    create_table :operations, primary_key: [ :document_id, :revision ] do |t|
      t.references :document, null: false, foreign_key: true, index: false
      t.integer :revision, null: false
      t.references :user, null: false, foreign_key: true, index: false
      t.uuid :client_id, null: false # one browser tab
      t.integer :seq, null: false    # its 1st, 2nd, 3rd... change
      t.jsonb :ops, null: false
      t.datetime :created_at, null: false
      t.index [ :document_id, :client_id, :seq ], unique: true
    end

    # The whole text, now and then, so that going back to revision 90,123
    # replays 23 operations and not 90,123.
    create_table :snapshots, primary_key: [ :document_id, :revision ] do |t|
      t.references :document, null: false, foreign_key: true, index: false
      t.integer :revision, null: false
      t.text :content, null: false
    end
  end
end
