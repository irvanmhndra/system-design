module Issues
  module AddComment
    MENTION = /(?<![\w@])@([a-z0-9_]+)/

    def self.call(issue:, author:, body:)
      Comment.transaction do
        comment = issue.comments.create!(author:, body:)
        mentioned = issue.project.members.where(handle: body.to_s.scan(MENTION).flatten.uniq).to_a

        Watcher.add(issue, [ author, *mentioned ])
        Events.record(issue, author, "commented", { comment_id: comment.id, mentioned_user_ids: mentioned.map(&:id) })
        comment
      end
    end
  end
end
