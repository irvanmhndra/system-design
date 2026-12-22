# Deliveries we gave up on. Someone looks at the reason, fixes the cause, and
# sends them again.
class DeadLettersController < ApplicationController
  def index
    dead = mine.order(updated_at: :desc).limit(100)
    render json: { dead_letters: dead.map { |delivery| delivery.summary.merge(notification_id: delivery.notification_id) } }
  end

  def retry
    delivery = mine.find(params[:id])
    # On a row that's still dead, so clicking twice sends once. The provider
    # stays: if we never heard back from it, it's still the one to ask.
    Delivery.where(id: delivery.id, status: "dead").update_all(status: "pending", failures: 0, due_at: Time.current, updated_at: Time.current)
    AcceptNotification.nudge
    render json: delivery.reload.summary
  end

  private

  def mine = Delivery.where(status: "dead").joins(:notification).where(notifications: { client_id: current_client.id })
end
