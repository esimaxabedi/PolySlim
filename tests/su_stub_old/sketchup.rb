# frozen_string_literal: true

# Minimal SketchUp Ruby API stub - faithful to the OFFICIAL API surface the
# plugin touches. Deliberately does NOT invent methods (e.g. no HtmlDialog#on,
# which real SketchUp does not have). NEW-style variant: observers are Classes
# (SketchUp 2024+/2027, Ruby 3.4). For the OLD-style variant this file is
# regenerated with observers as Modules.

module Sketchup
  def self.version
    '27.0.264'
  end

  @observers = []
  class << self
    attr_reader :observers
  end

  def self.add_observer(o)
    @observers.push(o)
    true
  end

  def self.register_extension(_ext, _active)
    true
  end

  def self.send_action(_action)
    true
  end

  # ---- observers as CLASSES (2027 behaviour) ----
  module AppObserver; end
  module SelectionObserver; end

  class Cursor
    def initialize(_path, _x, _y); end
  end

  class Color
    attr_reader :red, :green, :blue, :alpha
    def initialize(r = 0, g = 0, b = 0, a = 255)
      @red = r; @green = g; @blue = b; @alpha = a
    end
  end

  class BoundingBox
    def center
      Geom::Point3d.new(0, 0, 0)
    end
  end

  class Selection
    include Enumerable
    def initialize
      @obs = []
    end

    def add_observer(o)
      @obs.push(o)
      true
    end

    def remove_observer(o)
      @obs.delete(o)
      true
    end

    def empty?
      (@ents || []).empty?
    end

    def <<(e)
      (@ents ||= []).push(e)
      self
    end

    def each(&blk)
      (@ents || []).each(&blk)
    end

    def bounds
      BoundingBox.new
    end
  end

  class OptionsProvider
    def [](_k); nil; end

    def []=(_k, _v); true; end
  end

  class Options
    def [](key)
      key == 'UnitsOptions' ? OptionsProvider.new : nil
    end
  end

  class ComponentDefinition
    attr_accessor :instances, :entities, :name

    def initialize
      @instances = []
      @entities = []
      @name = 'Definition'
    end
  end

  class Group
    attr_accessor :transformation, :definition

    def make_unique
      @definition = ComponentDefinition.new
      @definition.instances = [self]
      self
    end
  end

  class ComponentInstance
    attr_accessor :transformation, :definition

    def make_unique
      @definition = ComponentDefinition.new
      @definition.instances = [self]
      self
    end
  end

  class Image; end
  class Edge
    def faces; []; end
    def vertices; []; end
    def valid?; false; end
  end

  class Vertex
    def edges; []; end
    def valid?; false; end
  end

  class Material
    attr_accessor :color

    def initialize
      @color = Color.new(0, 0, 0)
    end
  end

  class PolygonMesh
    attr_reader :points, :polygons
    def initialize(points, polygons)
      @points = points
      @polygons = polygons
    end
  end

  class Face
    attr_accessor :material, :back_material, :layer

    def initialize(mesh = nil)
      @mesh = mesh
      @material = nil
      @back_material = nil
      @layer = nil
      @tex = {}
    end

    def mesh
      @mesh
    end

    # test hook: tex[mat] = [front_proj, back_proj]
    attr_accessor :tex

    def get_texture_projection(mat, front)
      pair = @tex[mat]
      return nil if pair.nil?
      front ? pair[0] : pair[1]
    end

    def position_material(_mat, _pairs, _front)
      true
    end

    def vertices
      []
    end

    def normal
      Geom::Vector3d.new(0, 0, 1)
    end

    def reverse!
      true
    end
  end

  class Entities < Array
    def add_face(*_pts)
      nil # the stub cannot build real faces; Rebuilder skips gracefully
    end

    def erase_entities(_list)
      true
    end

    def transform_entities(_t, _list)
      true
    end
  end

  class Model
    attr_reader :selection, :options

    def initialize
      @selection = Selection.new
      @options = Options.new
    end

    def active_entities
      @entities ||= Entities.new
    end

    def active_view
      nil
    end

    def start_operation(*); true; end
    def commit_operation; true; end
    def abort_operation; true; end
    def select_tool(_tool); true; end
  end

  def self.active_model
    @model ||= Model.new
  end
end

class SketchupExtension
  attr_accessor :description, :version, :creator, :copyright
  def initialize(title, path)
    @title = title
    @path = path
  end
end

module Geom
  class Point3d
    attr_reader :x, :y, :z

    def initialize(*a)
      @x, @y, @z = a.size == 1 && a[0].is_a?(Array) ? a[0] : a
    end

    def to_a
      [@x, @y, @z]
    end

    def transform(_t)
      self
    end
  end

  class Vector3d < Point3d; end

  class Transformation
    attr_reader :tag

    def initialize(tag = nil)
      @tag = tag
    end

    def self.rotation(_c, _ax, _ang)
      new
    end

    def *(other)
      other.is_a?(Transformation) ? other : self
    end

    def inverse
      self
    end

    def to_a
      [@tag.is_a?(Float) || @tag.is_a?(Integer) ? @tag : 0.0]
    end
  end
end

module UI
  MB_YESNOCANCEL = 3
  IDYES = 6
  IDNO = 7
  IDCANCEL = 2

  def self.messagebox(*_args)
    IDYES # default: "make unique" path for the shared-definition flow
  end

  module MenuStub
    def add_item(_c); self; end
    def add_separator; self; end
    def add_submenu(_n); self; end
    def restore; self; end
  end

  class Menu
    include MenuStub
    def initialize(_name = 'Extensions'); end
  end

  class Toolbar
    include MenuStub
    def initialize(_name); end
  end

  class Command
    attr_accessor :tooltip, :status_bar_text, :menu_text, :small_icon, :large_icon
    def initialize(_title); end

    def set_validation_proc(&_blk)
      @validation = _blk
    end

    def validation
      @validation
    end
  end

  def self.menu(_name)
    Menu.new
  end

  def self.toolbar(name)
    Toolbar.new(name)
  end

  def self.command(title, &_blk)
    Command.new(title, &_blk)
  end

  def self.add_context_menu_handler(&_blk)
    @ctx_handlers = (@ctx_handlers || []).push(_blk)
  end

  def self.context_handlers
    @ctx_handlers || []
  end

  def self.messagebox(*_args)
    IDYES # default: "make unique" for the shared-definition flow
  end

  def self.start_timer(_sec, _repeat = true, &_blk)
    1 # handle (blocks are NOT auto-fired; smoke fires manually where needed)
  end

  def self.stop_timer(_handle)
    true
  end

  def self.set_cursor(_cursor)
    1
  end

  # Faithful HtmlDialog stub: ONLY methods in the official API.
  class HtmlDialog
    STYLE_DIALOG = :dialog

    attr_reader :callbacks, :scripts

    def initialize(_opts)
      @visible = false
    end

    def set_file(_path); true; end

    def add_action_callback(name, &_blk)
      (@callbacks ||= {})[name.to_s] = _blk
      true
    end

    def show; @visible = true; true; end
    def close; @visible = false; true; end
    def visible?; @visible; end

    def execute_script(js)
      (@scripts ||= []).push(js.to_s)
      true
    end
  end
end

MF_ENABLED = 1
MF_GRAYED = 2

# drawing opcodes used by View#draw
GL_TRIANGLES = 1
GL_LINES = 2
