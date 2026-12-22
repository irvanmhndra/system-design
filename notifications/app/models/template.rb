class Template < ApplicationRecord
  PLACEHOLDER = /\{\{(\w+)\}\}/

  def variables = "#{subject} #{body}".scan(PLACEHOLDER).flatten.uniq
  def render(data) = [ subject, body ].map { |text| text.gsub(PLACEHOLDER) { data.fetch($1).to_s } }

  # Checked when the request comes in. An error there reaches the developer who
  # made it; an error in the worker reaches nobody.
  def check!(data)
    missing = variables - data.keys
    return if missing.empty?

    raise AppError.new("missing_data", "template #{key} needs: #{missing.join(", ")}", :unprocessable_content)
  end
end
