# Playlists, also ones several people edit at once (collaborative).
#
# Every change names items by id, not by index: "put item 41 after item 17",
# not "move index 3 to index 7". Two people editing the same list then can't
# clobber each other: an index means something else once the other edit has
# landed, an id doesn't. The order is a Rank string per item (as in Jira's
# board), so a move writes one row.
#
# Edits of one playlist take turns on the playlist's row. A playlist gets a
# handful of edits a minute even when it is popular to listen to, so the
# lock costs nothing, and it makes the 10,000-item limit and the version
# number exact.
class Playlists
  PAGE = 100

  def initialize(user) = @user = user

  def mine
    Playlist.where(user: @user)
            .or(Playlist.where(id: PlaylistCollaborator.where(user: @user).select(:playlist_id)))
            .includes(:user).order(updated_at: :desc, id: :desc)
  end

  def create(attributes)
    Playlist.create!(user: @user, **settings(attributes, defaults: { name: nil, collaborative: false, public: false }))
  end

  # What the listener may see: theirs, ones they collaborate on, public ones.
  # Anything else is 404, the same as one that doesn't exist.
  def visible(id)
    playlist = Playlist.includes(:user).find_by(id: Integer(id.to_s, exception: false))
    raise ActiveRecord::RecordNotFound unless playlist && (playlist.public || playlist.owner?(@user) || playlist.collaborator?(@user))

    playlist
  end

  def items(id, offset:, limit:)
    playlist = visible(id)
    offset = Integer(offset.presence || 0, exception: false)
    limit = Integer(limit.presence || PAGE, exception: false)
    unless offset&.>=(0) && limit&.between?(1, PAGE)
      raise AppError.new("invalid", "offset is 0 or more, limit 1 to #{PAGE}", :unprocessable_entity)
    end

    [ playlist, playlist.items.includes(:added_by, track: :artist).offset(offset).limit(limit).to_a ]
  end

  def update(id, attributes)
    edit(id, owner: true) do |playlist|
      changes = settings(attributes, defaults: playlist.slice(:name, :collaborative, :public).symbolize_keys)
      playlist.assign_attributes(changes)
      # Not collaborative any more: the others can't edit it, and don't see it.
      PlaylistCollaborator.where(playlist:).delete_all if playlist.collaborative_changed?(to: false)
      playlist
    end
  end

  def destroy(id)
    edit(id, owner: true, &:destroy!)
  end

  def add(id, track_id:, before: nil, after: nil)
    track = Track.find_by(id: track_id) if track_id.is_a?(Integer)
    raise AppError.new("unknown_track", "no such track", :unprocessable_entity) unless track

    edit(id) do |playlist|
      if playlist.items_count >= Playlist::MAX_ITEMS
        raise AppError.new("playlist_full", "a playlist has at most #{Playlist::MAX_ITEMS} tracks", :conflict)
      end

      item = playlist.items.create!(track:, added_by: @user, rank: place(playlist, before:, after:))
      playlist.items_count += 1
      item
    end
  end

  def move(id, item_id, before: nil, after: nil)
    edit(id) do |playlist|
      item = item!(playlist, item_id)
      raise AppError.new("invalid", "an item can't be placed next to itself", :unprocessable_entity) if [ before, after ].include?(item.id)

      item.update!(rank: place(playlist, before:, after:, moving: item))
      item
    end
  end

  def remove(id, item_id)
    edit(id) do |playlist|
      item!(playlist, item_id).destroy!
      playlist.items_count -= 1
    end
  end

  def add_collaborator(id, user_id)
    other = User.find_by(id: user_id) if user_id.is_a?(Integer)
    raise AppError.new("unknown_user", "no such listener", :unprocessable_entity) unless other

    edit(id, owner: true) do |playlist|
      raise AppError.new("not_collaborative", "make the playlist collaborative first", :conflict) unless playlist.collaborative
      raise AppError.new("invalid", "the owner can't be a collaborator", :unprocessable_entity) if playlist.owner?(other)

      PlaylistCollaborator.insert_all([ { playlist_id: playlist.id, user_id: other.id } ], unique_by: %i[playlist_id user_id])
    end
  end

  # The owner can remove anybody; a collaborator can remove themselves (leave).
  def remove_collaborator(id, user_id)
    playlist = visible(id)
    raise AppError.new("forbidden", "only the owner removes others", :forbidden) unless playlist.owner?(@user) || user_id == @user.id

    Playlist.transaction do
      playlist.lock!
      removed = PlaylistCollaborator.where(playlist:, user_id:).delete_all
      bump(playlist) if removed.positive?
    end
  end

  private

  def settings(attributes, defaults:)
    values = defaults.merge(attributes.to_h.symbolize_keys.slice(:name, :collaborative, :public))
    name = values[:name]
    unless name.is_a?(String) && name.strip.length.between?(1, 100)
      raise AppError.new("invalid", "name is 1 to 100 characters", :unprocessable_entity)
    end
    unless [ values[:collaborative], values[:public] ].all? { |v| v == true || v == false }
      raise AppError.new("invalid", "collaborative and public are true or false", :unprocessable_entity)
    end
    # As in the app: whoever may edit a list should know who sees it.
    if values[:collaborative] && values[:public]
      raise AppError.new("invalid", "a collaborative playlist can't be public", :unprocessable_entity)
    end

    { name: name.strip, collaborative: values[:collaborative], public: values[:public] }
  end

  # Runs a change with the playlist locked, after checking who may make it,
  # and moves the version on.
  def edit(id, owner: false)
    playlist = visible(id)
    may = playlist.owner?(@user) || (!owner && playlist.collaborative && playlist.collaborator?(@user))
    raise AppError.new("forbidden", owner ? "only the owner can do this" : "you can't edit this playlist", :forbidden) unless may

    Playlist.transaction do
      playlist.lock!
      result = yield playlist
      bump(playlist) unless playlist.destroyed?
      result
    end
  end

  def bump(playlist)
    playlist.version += 1
    playlist.updated_at = Time.current
    playlist.save!
  end

  def item!(playlist, item_id)
    playlist.items.find_by(id: item_id) || raise(AppError.new("unknown_item", "no such item in this playlist", :unprocessable_entity))
  end

  # The rank for a new place: right before `before`, right after `after`,
  # or at the end. `moving` is left out of the neighbours.
  def place(playlist, before:, after:, moving: nil)
    raise AppError.new("invalid", "give before or after, not both", :unprocessable_entity) if before && after

    others = playlist.items.unscope(:order)
    others = others.where.not(id: moving.id) if moving
    low, high =
      if after
        anchor = item!(playlist, after)
        [ anchor.rank, others.where("(rank, id) > (?, ?)", anchor.rank, anchor.id).order(:rank, :id).pick(:rank) ]
      elsif before
        anchor = item!(playlist, before)
        [ others.where("(rank, id) < (?, ?)", anchor.rank, anchor.id).order(rank: :desc, id: :desc).pick(:rank), anchor.rank ]
      else
        return Rank.after(others.maximum(:rank))
      end

    rank = Rank.between(low, high)
    return rank unless Rank.too_long?(rank)

    # The same gap was split too often: space the whole list out, then retry.
    respace!(playlist)
    place(playlist, before:, after:, moving: moving&.reload)
  end

  def respace!(playlist)
    ids = playlist.items.unscope(:order).order(:rank, :id).pluck(:id)
    ranks = ids.each_index.map { |i| Rank.spaced(i) }
    # One statement for the whole list (at most 10,000 rows), ids and ranks as two arrays.
    PlaylistItem.connection.update(PlaylistItem.sanitize_sql([ <<~SQL, "{#{ids.join(',')}}", "{#{ranks.join(',')}}" ]))
      UPDATE playlist_items p SET rank = v.rank
      FROM unnest(?::bigint[], ?::text[]) AS v(id, rank)
      WHERE p.id = v.id
    SQL
  end
end
