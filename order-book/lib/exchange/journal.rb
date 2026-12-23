module Exchange
  # Every command, in order, before it is carried out. One line each: a checksum
  # and JSON. Nothing is ever changed in it; it is the truth, and the state in
  # memory is only what follows from it.
  class Journal
    class Damaged < StandardError; end

    attr_reader :size

    def self.line(command)
      json = JSON.generate(command)
      "#{'%08x' % Zlib.crc32(json)} #{json}\n"
    end

    # Yields each command and where its line ends. Returns where the good part ends.
    #
    # A crash can leave half a line at the end; nobody was told that it succeeded,
    # so it counts as never sent. Bad lines with good ones after them are another
    # matter: something was lost that somebody was told. A person has to look at that.
    def self.read(path, from: 0)
      return from unless File.exist?(path)

      good, bad = from, false
      File.open(path, "rb") do |file|
        file.seek(from)
        file.each_line do |line|
          command = parse(line)
          if command.nil?
            bad = true
            # Without its end it was the last one, at least when it was read. The
            # exchange may be writing right now, and the next read would get the rest.
            break unless line.end_with?("\n")
          elsif bad
            raise Damaged, "#{path}: something is broken before byte #{file.pos}, and it isn't the end"
          else
            yield command, good + line.bytesize if block_given?
            good += line.bytesize
          end
        end
      end
      good
    end

    def self.parse(line)
      return unless line.end_with?("\n") && line[8] == " " && line[0, 8] == "%08x" % Zlib.crc32(line[9..-2])

      JSON.parse(line[9..].force_encoding("UTF-8"))
    end

    # good: where to go on, from read.
    def initialize(path, good, sync: true)
      @sync = sync
      @file = File.open(path, File::RDWR | File::CREAT | File::BINARY, 0o600)
      @file.truncate(good)
      @file.seek(good)
      @size = good
      File.open(File.dirname(path), &:fsync) # the name of a new file is part of the folder
    end

    # Many commands, one fsync: it takes as long for one as for a thousand.
    def append(commands)
      lines = commands.map { |command| self.class.line(command) }.join
      @file.write(lines)
      @file.flush
      to_disk if @sync
      @size += lines.bytesize
    end

    def close = @file.close

    private

    # On a Mac, fsync only hands the data to the drive, which may keep it in its own
    # memory for a while. This waits until it is really written.
    FULL_FSYNC = 51

    def to_disk = RUBY_PLATFORM.include?("darwin") ? @file.fcntl(FULL_FSYNC, 0) : @file.fsync
  end
end
