class DocumentsController < ApplicationController
  def index
    documents = Document.visible_to(current_user).order(updated_at: :desc).limit(100)
    render json: { documents: documents.pluck(:id, :title, :revision).map { |id, title, revision| { id:, title:, revision: } } }
  end

  def create
    title = params[:title].to_s.delete("\u0000").strip
    raise AppError.new("invalid_title", "title must be 1 to 200 characters", :unprocessable_content) unless title.length.between?(1, 200)

    render json: details(Document.create!(owner: current_user, title:)), status: :created
  end

  def show = render(json: details(document))

  # {"handle": "budi", "role": "editor"}; role null takes the access away.
  def share
    need_role!("owner")
    role = params[:role]
    raise AppError.new("invalid_role", "role must be viewer, editor or null", :unprocessable_content) unless role.nil? || Share::ROLES.include?(role)

    user = User.find_by!(handle: params[:handle].to_s)
    raise AppError.new("invalid_role", "the owner always has access", :unprocessable_content) if user.id == document.owner_id

    role ? Share.upsert({ document_id: document.id, user_id: user.id, role: }) : Share.where(document:, user:).delete_all
    ActionCable.server.broadcast("#{document.stream}:access", {})
    render json: { shares: document.shares.reload.includes(:user).map { |share| { handle: share.user.handle, role: share.role } }.sort_by { |share| share[:handle] } }
  end

  private

  # Text and revision come from the same row, so they always belong together.
  def details(document) = document.slice(:id, :title, :revision, :content).merge(role: document.role_of(current_user))
end
