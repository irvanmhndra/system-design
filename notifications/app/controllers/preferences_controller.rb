class PreferencesController < ApplicationController
  def index = render_preferences

  def update
    category, channel, enabled = params.values_at(:category, :channel, :enabled)
    unless Preference::CATEGORIES.include?(category) && Preference::CHANNELS.include?(channel) && [ true, false ].include?(enabled)
      raise AppError.new("invalid_preference", "category: #{Preference::CATEGORIES.join(" or ")}; channel: " \
                                               "#{Preference::CHANNELS.join(", ")}; enabled: true or false", :unprocessable_content)
    end

    Preference.upsert({ user_id: user.id, category:, channel:, enabled: })
    render_preferences
  end

  private

  def user = @user ||= User.find(params[:user_id])

  def render_preferences
    saved = user.preferences.reload.to_h { |preference| [ [ preference.category, preference.channel ], preference.enabled ] }
    all = Preference::CATEGORIES.product(Preference::CHANNELS)
    render json: { preferences: all.map { |category, channel| { category:, channel:, enabled: saved.fetch([ category, channel ], true) } } }
  end
end
