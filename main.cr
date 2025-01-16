# SPDX-FileCopyrightText: Yorhel <projects@yorhel.nl>
# SPDX-License-Identifier: AGPL-3.0-only
require "option_parser"
require "string_scanner"
require "html"
require "http/server"


min_delay = 0.seconds
max_delay = 0.seconds
bind_addr = "tcp://127.0.0.1:8000/"

OptionParser.parse do |parser|
  parser.banner = "Usage: infinite-slop [arguments]"
  parser.on("--bind=ADDR", "Bind address") {|s| bind_addr = s }
  parser.on("--min-delay=MS", "Minimum random delay") {|s| min_delay = s.to_i.milliseconds }
  parser.on("--max-delay=MS", "Maximum random delay") {|s| max_delay = s.to_i.milliseconds }
  parser.on("-h", "--help", "Show this help") do
    puts parser
    exit
  end
end

max_delay -= min_delay
max_delay = 0.second if max_delay < 0.second



struct Template
  @@rand_files = Hash(String, RandFile).new
  @@inc_files = Hash(String, Literal | Template).new

  @tokens = [] of Token

  alias Token = Template | Literal | RandFile | Repeat | ForkRNG | HTMLFunc | SlugFunc | UCFirstFunc

  struct Literal
    def initialize(@str : String)
    end

    def write(r, io)
      io << @str
    end
  end

  struct RandFile
    def initialize(@lines : Array(Literal | Template))
    end

    def write(r, io)
      @lines.sample(r).write r, io
    end
  end

  class Repeat
    def initialize(@min : UInt32, @max : UInt32, @content : Token)
      raise "max < min in repeat function" if @max < @min
    end

    def write(r, io)
      (0..r.rand @min..@max).each { @content.write r, io }
    end
  end

  class ForkRNG
    def initialize(@content : Token)
    end

    def write(r, io)
      @content.write r.dup, io
    end
  end

  class HTMLFilter < IO
    def initialize(@raw : IO)
    end

    def read(slice : Bytes)
      raise "Filter is write-only"
    end

    def write(slice : Bytes) : Nil
      HTML.escape slice, @raw
    end
  end

  class HTMLFunc
    def initialize(@content : Token)
    end

    def write(r, io)
      @content.write r, HTMLFilter.new io
    end
  end

  class SlugFilter < IO
    @haschr = 0

    def initialize(@raw : IO)
    end

    def read(slice : Bytes)
      raise "Filter is write-only"
    end

    def write(slice : Bytes) : Nil
      # XXX: This function is crap, slow and doesn't do unicode.
      slice.each do |b|
        case b
        when 0x30...0x39, 0x41...0x5a, 0x61...0x7a # 0-9A-Za-z
          @raw.write_byte 0x2D if @haschr == 2
          @raw.write_byte b | 0x20 # lowercase
          @haschr = 1
        else
          @haschr = 2 if @haschr == 1
        end
      end
    end
  end

  class SlugFunc
    def initialize(@content : Token)
    end

    def write(r, io)
      @content.write r, SlugFilter.new io
    end
  end

  class UCFirstFilter < IO
    @done = false

    def initialize(@raw : IO)
    end

    def read(slice : Bytes)
      raise "Filter is write-only"
    end

    # TODO: Unicode & skip non-alpha prefix
    def write(slice : Bytes) : Nil
      if !@done && slice.size > 0 && slice[0] >= 0x61 && slice[0] <= 0x7A
        @raw.write_byte slice[0] & ~0x20
        @raw.write slice[1..]
      else
        @raw.write slice
      end
      @done = true
    end
  end

  class UCFirstFunc
    def initialize(@content : Token)
    end

    def write(r, io)
      @content.write r, UCFirstFilter.new io
    end
  end

  def initialize(@tokens)
  end

  def self.load_randfile(fn)
    num = 0
    lst = [] of Literal | Template
    File.each_line(fn) do |line|
      num += 1
      lst << parse "#{fn} line #{num}", line
    end
    RandFile.new lst
  end

  def self.parse(loc, str)
    unless str.includes? '{'
      return Literal.new str.chomp '\n'
    end
    s = StringScanner.new str
    t = [] of Token
    while l = s.scan_until '{'
      t << Literal.new l[0..-2] if l.size > 1
      if s.scan '{'
        t << Literal.new "{"
        next
      end
      s.skip /\s*/

      # Grab the content part first
      if s.scan /([^}]*)<\s*([^ }]+)\s*}/
        f = s[1]
        @@inc_files[s[2]] ||= load s[2]
        v = @@inc_files[s[2]]
      elsif s.scan /([^}]*)\$([^ }]+)\s*}/
        f = s[1]
        @@rand_files[s[2]] ||= load_randfile s[2]
        v = @@rand_files[s[2]]
      else
        raise "Parser error at #{loc} offset #{s.offset}"
      end

      # Parse and apply functions in reverse order
      until f.empty?
        if m = f.match /repeat\s+([0-9]+)\s([0-9]+)\s+$/
          v = Repeat.new m[1].to_u32, m[2].to_u32, v
          f = m.pre_match
        elsif m = f.match /forkrng\s+$/
          v = ForkRNG.new v
          f = m.pre_match
        elsif m = f.match /html\s+$/
          v = HTMLFunc.new v
          f = m.pre_match
        elsif m = f.match /slug\s+$/
          v = SlugFunc.new v
          f = m.pre_match
        elsif m = f.match /ucfirst\s+$/
          v = UCFirstFunc.new v
          f = m.pre_match
        else
          raise "Parser error at #{loc} offset #{s.offset}"
        end
      end
      t << v
    end
    t << Literal.new s.rest.chomp '\n' unless s.eos?
    new t
  end

  def self.load(fn)
    parse fn, File.read fn
  end

  def write(r, io)
    @tokens.each { |t| t.write r, io }
  end
end

root = Template.load "template.html"


server = HTTP::Server.new do |context|
  sleep min_delay + max_delay * Random.rand
  req, res = context.request, context.response
  res.content_type = "text/html; charset=utf8"

  c = Crystal::Hasher.new 0, 0
  c.string req.path
  c.bool false
  req.query.try {|q| c.string q}
  r = Random.new c.result
  root.write r, res
end
server.bind bind_addr
server.listen
