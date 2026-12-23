class MerchantsController < ApplicationController
  before_action :authenticate!, except: :create

  # The key is shown once; we only keep its digest.
  def create
    api_key = "sk_#{SecureRandom.alphanumeric(40)}"
    merchant = Merchant.create!(uid: Pay.uid("mer"), name: text_param(:name, 100, required: true), webhook_url:, api_key_digest: Merchant.digest(api_key))
    render json: merchant.as_public.merge(api_key:, webhook_secret: merchant.webhook_secret), status: :created
  end

  def show = render(json: merchant.as_public)

  def update
    merchant.update!(webhook_url:) if params.key?(:webhook_url)
    render json: merchant.as_public
  end

  def balance = render(json: { balances: Ledger.balances(merchant) })

  private

  def webhook_url
    url = text_param(:webhook_url, 500) or return
    SafeAddress.parse(url).to_s
  rescue SafeAddress::Refused => e
    invalid!("webhook_url: #{e.message}")
  end
end
