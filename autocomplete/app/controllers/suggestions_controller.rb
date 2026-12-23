class SuggestionsController < ApplicationController
  # The same answer for everybody, so browsers and a CDN may keep it for a
  # moment. "n" is asked for all day long and hardly ever gets here.
  def show
    prefix = typed
    # Nothing that long is ever suggested; and it's no mistake to paste a text.
    result = prefix.length > Typeahead::MAX_LENGTH ? nil : Gateway.instance.suggest(prefix, limit)
    if result.nil? || result.complete
      response.headers["Cache-Control"] = "public, max-age=30, stale-while-revalidate=60"
    else
      # A shard is away. What the others have is better than nothing, but nobody should keep it.
      response.headers["Cache-Control"] = "no-store"
    end
    render json: { query: prefix, version: result&.version, complete: result.nil? || result.complete, suggestions: result&.suggestions || [] }
  end
end
