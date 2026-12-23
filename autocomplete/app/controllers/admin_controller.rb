class AdminController < ApplicationController
  before_action :authenticate!

  def status
    serving = Serving.row
    render json: {
      active: serving.active_id, previous: serving.previous_id, target: serving.target_id, pinned: serving.pinned,
      snapshots: Snapshot.order(id: :desc).limit(20).map do |s|
        { version: s.id, state: s.state, error: s.error, phrases: s.phrases, shards: s.shards.map { |shard| shard.slice("from", "phrases", "bytes") }, created_at: s.created_at.iso8601 }
      end,
      nodes: Node.live.order(:shard, :address).map { |n| { address: n.address, shard: n.shard, versions: n.versions, error: n.error } }
    }
  end

  # The pipeline builds within a second.
  def build
    Serving.row.update_columns(build_requested: true)
    head :accepted
  end

  def activate
    serving = Serving.rollback!(params[:version])
    render json: { active: serving.active_id, target: serving.target_id, pinned: serving.pinned }, status: :accepted
  end

  def unpin
    Serving.row.update_columns(pinned: false)
    head :no_content
  end

  def blocked_terms = render(json: { terms: BlockedTerm.order(:term).pluck(:term) })

  def block
    render json: { term: }, status: :created if BlockedTerm.insert_all([ { term: } ], unique_by: :term)
  end

  def unblock
    raise ActiveRecord::RecordNotFound if BlockedTerm.where(term:).delete_all.zero?

    head :no_content
  end

  private

  def term
    @term ||= begin
      invalid!("term must be text") unless params[:term].is_a?(String)
      value = Typeahead.phrase(params[:term])
      invalid!("term must have 1 to #{Typeahead::MAX_LENGTH} characters") unless value.length.between?(1, Typeahead::MAX_LENGTH)
      value
    end
  end

  def authenticate!
    expected = Typeahead.settings.admin_token
    given = request.authorization.to_s[/\ABearer (\S+)\z/, 1]
    render_error("unauthorized", "missing or invalid token", :unauthorized) unless expected && given && ActiveSupport::SecurityUtils.secure_compare(given, expected)
  end
end
