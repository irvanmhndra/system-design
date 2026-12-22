# Plays the part of S3. No login: the signed token in the URL is the permission.
class ObjectsController < ApplicationController
  skip_before_action :authenticate!
  before_action :verify_token

  def update
    ObjectStore.write(@object["key"], request.body, sha: @object["sha"], size: @object["size"])
    head :no_content
  rescue ObjectStore::BadObject => e
    render_error("bad_object", e.message, :unprocessable_content)
  end

  def show
    raise ActiveRecord::RecordNotFound unless ObjectStore.exist?(@object["key"])

    send_file ObjectStore.path(@object["key"]), type: "application/octet-stream"
  end

  private

  def verify_token
    @object = ObjectStore.verify(params[:token], action_name == "show" ? "get" : "put")
    render_error("invalid_url", "this URL is invalid or has expired", :forbidden) unless @object
  end
end
