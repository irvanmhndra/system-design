class CreateJiraTables < ActiveRecord::Migration[8.1]
  def change
    create_table :organizations do |t|
      t.string :name, null: false
      t.timestamps
    end

    create_table :users do |t|
      t.references :organization, null: false, foreign_key: true, index: false
      t.string :handle, null: false
      t.string :name, null: false
      t.timestamps
      t.index [ :organization_id, :handle ], unique: true
    end

    create_table :projects do |t|
      t.references :organization, null: false, foreign_key: true, index: false
      t.string :key, null: false
      t.string :name, null: false
      # The source of issue numbers. Bumped with one atomic UPDATE (see Project#next_number!).
      t.integer :issue_counter, null: false, default: 0
      t.timestamps
      t.index [ :organization_id, :key ], unique: true
      t.check_constraint "key ~ '^[A-Z][A-Z0-9]{1,9}$'", name: "projects_key_format"
    end

    create_table :project_members do |t|
      t.references :project, null: false, foreign_key: true, index: false
      t.references :user, null: false, foreign_key: true
      t.string :role, null: false, default: "member"
      t.timestamps
      t.index [ :project_id, :user_id ], unique: true
      t.check_constraint "role IN ('admin', 'member', 'viewer')", name: "project_members_role"
    end

    # A workflow is DATA, not code: each project has its own statuses and the
    # moves allowed between them.
    create_table :statuses do |t|
      t.references :project, null: false, foreign_key: true, index: false
      t.string :name, null: false
      t.string :category, null: false
      t.integer :position, null: false
      t.index [ :project_id, :name ], unique: true
      t.index [ :project_id, :id ], unique: true # target of the composite FK on issues
      t.check_constraint "category IN ('todo', 'in_progress', 'done')", name: "statuses_category"
    end

    create_table :workflow_transitions do |t|
      t.references :project, null: false, foreign_key: true, index: false
      t.references :from_status, null: false, foreign_key: { to_table: :statuses }
      t.references :to_status, null: false, foreign_key: { to_table: :statuses }
      t.index [ :project_id, :from_status_id, :to_status_id ], unique: true, name: "index_workflow_transitions_uniqueness"
    end

    create_table :sprints do |t|
      t.references :project, null: false, foreign_key: true, index: false
      t.string :name, null: false
      t.string :goal
      t.string :state, null: false, default: "future"
      t.datetime :started_at
      t.datetime :completed_at
      # Snapshots, so velocity stays correct after issues move on.
      t.integer :committed_points
      t.integer :completed_points
      t.timestamps
      t.index [ :project_id, :id ], unique: true # target of the composite FK on issues
      # The database itself guarantees one active sprint per project.
      t.index :project_id, unique: true, where: "state = 'active'", name: "index_sprints_one_active_per_project"
      t.check_constraint "state IN ('future', 'active', 'closed')", name: "sprints_state"
    end

    create_table :issues do |t|
      t.references :project, null: false, foreign_key: true, index: false
      t.integer :number, null: false # ENG-42 => number 42
      t.string :issue_type, null: false, default: "task"
      t.string :title, null: false
      t.text :description
      t.bigint :status_id, null: false
      t.integer :priority, null: false, default: 3
      t.references :assignee, foreign_key: { to_table: :users }, index: false
      t.references :reporter, null: false, foreign_key: { to_table: :users }
      t.bigint :sprint_id
      t.bigint :parent_id
      t.integer :story_points
      # COLLATE "C": compare byte by byte. With a language collation Postgres
      # could sort "a1" and "A1" differently from Ruby, and ranks would break.
      t.string :rank, null: false, collation: "C"
      t.datetime :resolved_at
      t.integer :lock_version, null: false, default: 0
      t.timestamps

      t.virtual :search_vector, type: :tsvector, stored: true, as: <<~SQL.squish
        setweight(to_tsvector('english', coalesce(title, '')), 'A') ||
        setweight(to_tsvector('english', coalesce(description, '')), 'B')
      SQL

      t.index [ :project_id, :number ], unique: true
      t.index [ :project_id, :id ], unique: true # target of the composite FK for parent_id
      # The indexes the board, the backlog and search actually use.
      t.index [ :sprint_id, :rank ], order: { rank: :asc }
      t.index [ :project_id, :status_id ]
      t.index [ :assignee_id, :updated_at ]
      t.index [ :project_id, :created_at, :id ]
      t.index [ :project_id, :updated_at, :id ]
      t.index :search_vector, using: :gin
      t.check_constraint "issue_type IN ('epic', 'story', 'task', 'bug')", name: "issues_type"
      t.check_constraint "priority BETWEEN 1 AND 5", name: "issues_priority"
      t.check_constraint "story_points IS NULL OR story_points >= 0", name: "issues_story_points"
    end

    # DEFERRABLE (checked at the end of a statement, not per row) so the one
    # big UPDATE in Issues::RebalanceRanks can swap ranks between rows.
    add_unique_constraint :issues, [ :project_id, :rank ], deferrable: :immediate, name: "issues_project_rank_unique"

    # Composite foreign keys: the database refuses an issue whose status,
    # sprint or parent belongs to a different project, even if the code has a bug.
    add_foreign_key :issues, :statuses, column: [ :project_id, :status_id ], primary_key: [ :project_id, :id ], name: "issues_status_same_project"
    add_foreign_key :issues, :sprints, column: [ :project_id, :sprint_id ], primary_key: [ :project_id, :id ], name: "issues_sprint_same_project"
    add_foreign_key :issues, :issues, column: [ :project_id, :parent_id ], primary_key: [ :project_id, :id ], name: "issues_parent_same_project"

    # Append-only history. Written in the same transaction as the change it describes.
    create_table :issue_events do |t|
      t.references :issue, null: false, foreign_key: true, index: false
      t.references :actor, null: false, foreign_key: { to_table: :users }
      t.string :kind, null: false
      t.jsonb :data, null: false, default: {}
      t.datetime :created_at, null: false
      t.index [ :issue_id, :id ]
    end

    create_table :comments do |t|
      t.references :issue, null: false, foreign_key: true, index: false
      t.references :author, null: false, foreign_key: { to_table: :users }
      t.text :body, null: false
      t.timestamps
      t.index [ :issue_id, :id ]
    end

    create_table :watchers do |t|
      t.references :issue, null: false, foreign_key: true, index: false
      t.references :user, null: false, foreign_key: true
      t.datetime :created_at, null: false
      t.index [ :issue_id, :user_id ], unique: true
    end

    create_table :notifications do |t|
      t.references :user, null: false, foreign_key: true, index: false
      t.references :issue_event, null: false, foreign_key: true
      t.datetime :read_at
      t.datetime :created_at, null: false
      # A retried fan-out job can't notify anyone twice. Also the feed's index:
      # sort by event, because jobs can finish out of order, so a notification's
      # own id doesn't say which thing happened first.
      t.index [ :user_id, :issue_event_id ], unique: true
      t.index [ :user_id, :issue_event_id ], where: "read_at IS NULL", name: "index_notifications_unread"
    end
  end
end
