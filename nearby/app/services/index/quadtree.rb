module Index
  # A square with too many entries is cut into four. So the squares are small in a
  # city and huge at sea, where a grid has the same size everywhere.
  #
  # The price: it lives in the memory of one process, and every move may change
  # the tree. A grid cell is just a key, and any store will do.
  class Quadtree
    FULL = 16
    DEEPEST = 26 # half a meter; a hundred phones in one room must not cut forever

    Node = Struct.new(:south, :north, :west, :east, :depth, :entries, :children, :size)

    def initialize
      @root = Node.new(-90.0, 90.0, -180.0, 180.0, 0, {}, nil, 0)
      @where = {}
    end

    def size = @where.size
    def fullest = fullest_in(@root)
    def depth = depth_of(@root)

    def put(id, lat, lng)
      delete(id)
      @where[id] = [ lat, lng ]
      node = @root
      while node.children
        node.size += 1
        node = child(node, lat, lng)
      end
      node.size += 1
      node.entries[id] = [ lat, lng ]
      cut(node) if node.size > FULL && node.depth < DEEPEST
    end

    def delete(id)
      lat, lng = @where.delete(id)
      return unless lat

      node, path = @root, []
      while node.children
        path << node
        node = child(node, lat, lng)
      end
      node.entries.delete(id)
      node.size -= 1
      path.reverse_each do |parent|
        parent.size -= 1
        # Much less than full, or two phones could cut and join it all day.
        join(parent) if parent.size <= FULL / 2
      end
    end

    # Always opens what could be nearest: a square counts with its nearest corner
    # or side, an entry with its distance. The first entries that come up are the answer.
    def nearest(lat, lng, count, within: Geo::HALF_WAY_ROUND)
      queue, found = [], []
      push(queue, 0.0, @root)
      while found.size < count && (meters, item = queue.pop)
        break if meters > within

        if !item.is_a?(Node)
          found << [ meters, *item ]
        elsif item.children
          item.children.each { |node| push(queue, Geo.at_least(lat, lng, node.south, node.north, node.west, node.east), node) if node.size.positive? }
        else
          item.entries.each { |id, place| push(queue, Geo.distance(lat, lng, *place), [ id, *place ]) }
        end
      end
      found
    end

    private

    # Furthest first, so that pop takes the nearest.
    def push(queue, meters, item) = queue.insert(queue.bsearch_index { |other, _| other <= meters } || queue.size, [ meters, item ])

    def child(node, lat, lng)
      node.children[(lat >= (node.south + node.north) / 2 ? 2 : 0) + (lng >= (node.west + node.east) / 2 ? 1 : 0)]
    end

    def cut(node)
      lat, lng = (node.south + node.north) / 2, (node.west + node.east) / 2
      node.children = [ [ node.south, lat, node.west, lng ], [ node.south, lat, lng, node.east ], [ lat, node.north, node.west, lng ], [ lat, node.north, lng, node.east ] ]
                      .map { |box| Node.new(*box, node.depth + 1, {}, nil, 0) }
      node.entries.each do |id, place|
        part = child(node, *place)
        part.entries[id] = place
        part.size += 1
      end
      node.entries = {}
      node.children.each { |part| cut(part) if part.size > FULL && part.depth < DEEPEST }
    end

    def join(node)
      return unless node.children

      node.entries = everything(node)
      node.children = nil
    end

    def everything(node) = node.children ? node.children.map { |part| everything(part) }.reduce(:merge) : node.entries
    def fullest_in(node) = node.children ? node.children.map { |part| fullest_in(part) }.max : node.size
    def depth_of(node) = node.children ? node.children.map { |part| depth_of(part) }.max : node.depth
  end
end
