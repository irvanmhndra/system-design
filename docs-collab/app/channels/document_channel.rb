# What the browser listens to while a document is open: changes, cursors, and
# who's there. Changes are SENT over HTTP (OperationsController), because there
# every request gets an answer.
class DocumentChannel < ApplicationCable::Channel
  def subscribed
    @user = User.from_token(params[:token])
    @document = Document.find_by(id: params[:document_id])
    @client_id = params[:client_id].to_s.first(36)
    return reject unless allowed?

    stream_from @document.stream
    # An open connection would keep getting changes after access was taken away.
    stream_from("#{@document.stream}:access") { leave unless allowed? }
  end

  # Where my cursor is. Never stored: a second later it's old news.
  def cursor(data)
    return unless data["position"].is_a?(Integer) && data["revision"].is_a?(Integer)

    broadcast(type: "cursor", position: data["position"], revision: data["revision"])
  end

  def unsubscribed
    broadcast(type: "left") if @joined
  end

  private

  def allowed? = @user.present? && @document.present? && @document.role_of(@user).present?

  def broadcast(message)
    @joined = true
    ActionCable.server.broadcast(@document.stream, { client_id: @client_id, name: @user.handle, **message })
  end

  def leave
    transmit({ type: "access_removed" })
    stop_all_streams
  end
end
