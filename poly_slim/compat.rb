# frozen_string_literal: true

# PolySlim - API compatibility helpers
#
# SketchUp changed its observer API: on recent versions (2024+ / 2027)
# observers such as Sketchup::AppObserver and Sketchup::SelectionObserver
# are Classes, while older versions shipped them as Modules. Including a
# Class raises "TypeError: wrong argument type Class (expected Module)"
# and subclassing a Module raises "TypeError: superclass must be a Class".
#
# PolySlim.make_observer builds a concrete observer class that satisfies
# is_a?(base) in both cases, so the same plugin runs on SketchUp
# 2020 through 2027.

module PolySlim
  def self.make_observer(base, &body)
    raise ArgumentError, 'observer base is nil' if base.nil?
    klass = if base.is_a?(Class)
              Class.new(base)
            else
              k = Class.new(Object)
              k.include(base)
              k
            end
    klass.class_eval(&body) if block_given?
    klass
  end
end
