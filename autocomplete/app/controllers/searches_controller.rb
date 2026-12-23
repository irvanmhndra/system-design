class SearchesController < ApplicationController
  # Somebody searched (pressed enter, or took a suggestion). Not every key press:
  # "ne" is on the way to something, not a search.
  def create
    invalid!("query must be text") unless params[:query].is_a?(String)
    phrase = Typeahead.phrase(params[:query])
    invalid!("query must have 1 to #{Typeahead::MAX_LENGTH} characters") unless phrase.length.between?(1, Typeahead::MAX_LENGTH)

    session = session_id
    History.add(session, phrase)
    render json: { counted: SearchLog.record(session, phrase) }, status: :accepted
  end
end
