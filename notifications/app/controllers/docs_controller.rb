# Development only (see config/routes.rb): Swagger UI for docs/openapi.yaml,
# so you can read the contract and "Try it out" against this server.
class DocsController < ActionController::API
  SWAGGER_UI = "https://cdn.jsdelivr.net/npm/swagger-ui-dist@5.17.14".freeze

  def show
    render html: <<~HTML.html_safe
      <!doctype html>
      <html>
        <head>
          <meta charset="utf-8"><title>#{Rails.root.basename} API</title>
          <link rel="stylesheet" href="#{SWAGGER_UI}/swagger-ui.css">
        </head>
        <body>
          <div id="ui"></div>
          <script src="#{SWAGGER_UI}/swagger-ui-bundle.js"></script>
          <script>SwaggerUIBundle({ url: "/docs/openapi.yaml", dom_id: "#ui", persistAuthorization: true });</script>
        </body>
      </html>
    HTML
  end

  def spec = send_file(Rails.root.join("docs/openapi.yaml"), type: "application/yaml", disposition: "inline")
end
