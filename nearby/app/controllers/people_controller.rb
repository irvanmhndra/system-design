class PeopleController < ApplicationController
  def create
    name = params[:name]
    invalid!("name must be text of 1 to 50 characters") unless name.is_a?(String) && name.valid_encoding? && name.strip.length.between?(1, 50) && !name.include?("\0")
    person, token = Person.register(params[:role], name.strip)
    render json: { id: person.id, role: person.role, name: person.name, token: }, status: :created
  end
end
