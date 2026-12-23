module Index
  # The same as Locations, without Redis: to compare it with the quadtree.
  class Grid
    def initialize
      @cells = {}
      @where = {}
    end

    def put(id, lat, lng)
      cell = Cells.at(lat, lng)
      delete(id) if @where[id] != cell
      @where[id] = cell
      (@cells[cell] ||= {})[id] = [ lat, lng ]
    end

    def delete(id)
      cell = @where.delete(id) or return
      @cells[cell].delete(id)
      @cells.delete(cell) if @cells[cell].empty?
    end

    def size = @where.size
    def fullest = @cells.each_value.map(&:size).max || 0

    def nearest(lat, lng, count, within: 50_000.0)
      Cells.nearest(lat, lng, count, within:) { |cells| cells.flat_map { |cell| @cells[cell]&.map { |id, place| [ id, *place ] } || [] } }
    end
  end
end
