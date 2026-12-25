#!/usr/bin/env luajit
-- http://lua-users.org/wiki/ObjectOrientationTutorial
-- : syntax sugar
--      call function
--      insert table as self
local MyClass = {}
MyClass.__index = MyClass

function MyClass.new(value)
    local obj = setmetatable({}, MyClass)
    obj.value = value
    return obj
end

function MyClass.set_value(self, newval)
    self.value = newval
end

function MyClass.get_value(self)
    return self.value
end

print("Myclass ver1:")

local obj = MyClass.new(3)
print(obj:get_value())
obj:set_value(4)
print(obj:get_value())

--
print("My class ver2")
local MyClass = {}
MyClass.__index = MyClass

setmetatable(MyClass, {
    __call = function(cls, ...)
        return cls.new(...)
    end,
})

function MyClass.new(value)
    local obj = setmetatable({}, MyClass)
    obj.value = value
    return obj
end

function MyClass:set_value(newval)
    self.value = newval
end

function MyClass:get_value()
    return self.value
end

local obj = MyClass(3)
print(obj:get_value())
obj:set_value(4)
print(obj:get_value())

-- Inheritance
print("Inheritance")
local BaseClass = {}
BaseClass.__index = BaseClass

setmetatable(BaseClass, {
    __call = function(cls, ...)
        local obj = setmetatable({}, cls)
        obj:_init(...)
        return obj
    end,
})

function BaseClass:_init(value)
    -- print(debug.traceback("BaseClass::_init"))
    self.value = value
end

function BaseClass:set_value(newval)
    self.value = newval
end

function BaseClass:get_value()
    return self.value
end

local DerivedClass = {}
DerivedClass.__index = DerivedClass

setmetatable(DerivedClass, {
    __index = BaseClass, -- inheritance
    __call = function(cls, ...)
        local obj = setmetatable({}, cls)
        obj:_init(...)
        return obj
    end,
})

function DerivedClass:_init(val1, val2)
    BaseClass._init(self, val1)
    self.value2 = val2
end

function DerivedClass:get_value()
    return self.value + self.value2
end

local obj = DerivedClass(1, 2)
print(obj:get_value())
obj:set_value(3)
print(obj:get_value())

--------------------------------------------------------------------------------
--- Class
print('\nDog class')
local Dog = {}
Dog.__index = Dog

function Dog:new()
    print(debug.traceback('Dog:new()'))
    local obj = {sound='woof'}
    return setmetatable(obj, self)
end

function Dog:make_sound()
    print('I say '..self.sound)
end
--------------------------------------------------------------------------------
-- create object
local mr_dog = Dog:new()
mr_dog:make_sound()

--
local LoudDog = Dog:new()
LoudDog.__index = LoudDog

function LoudDog:new()
    local obj = {}
    return setmetatable(obj, self)
end

function LoudDog:make_sound()
    local s = self.sound .. ' '
    print(s .. s .. s)
end

local seymour = LoudDog:new()
seymour:make_sound()

-- Rectangle
local Rectangle = {area=0, length=0, width=0}
Rectangle.__index = Rectangle

function Rectangle:new(o, length, width)
    o = o or {}
    setmetatable(o, self)
    o.length = length or 0
    o.width = width or 0
    o.area = o.length * o.width
    return o
end

function Rectangle:print_area()
    print("Area:", self.area)
end

function Rectangle:__tostring()
    return string.format(
        "length: %d, width: %d, area: %d",
        self.length,
        self.width,
        self.area
    )
end

local r1 = Rectangle:new(nil, 10, 20)
r1:print_area()

local r2 = Rectangle:new(nil, 3, 4)
r2:print_area()
r1:print_area()
print(r1)
print(r2)

--- Shape Base class
local Shape = {area=0}
Shape.__index = Shape

function Shape:new(o, side)
    o = o or {}
    setmetatable(o, self)
    o.side = side or 0
    o.area = o.side * o.side
    return o
end

function Shape:print_area()
    print("Area: ", self.area)
end

-- Square derived class
local Square = Shape:new()
Square.__index = Square

function Square:new(o, side)
    o = o or Shape:new(o, side)
    setmetatable(o, self)
    return o
end

function Square:print_area()
    print("Area of Square: ", self.area)
end

-- create object
local myshape = Shape:new(nil, 10)
local myshape2 = Shape:new(nil, 3)
local mysquare = Square:new(nil, 20)
local mysquare2 = Square:new(nil, 2)
myshape:print_area()
mysquare:print_area()
myshape2:print_area()
mysquare2:print_area()


local Character = {}
Character.__index = Character

function Character:new(name, health)
    local instance = {
        name = name,
        health = health,
        level = 1
    }
    setmetatable(instance, Character)
    return instance
end

function Character:take_damage(amount)
    self.health = self.health - amount
    print(self.name .. " took " .. amount
        .. " damage. Health is now " .. self.health)
end

function Character:display_status()
    print(string.format(
        "Name: %s | Level: %d | Health: %d",
        self.name,
        self.level,
        self.health
    ))
end

local Warrior = {}
Warrior.__index = Warrior

setmetatable(Warrior, { __index = Character})

function Warrior:new(name, health, armor)
    local instance = Character:new(name, health)
    instance.armor = armor
    setmetatable(instance, Warrior)
    return instance
end

function Warrior:shield_bash()
    print(self.name .. " performs a shield bash, using armor rating "
        .. self.armor)
end

local my_warrior = Warrior:new("Thorin", 150, 25)
my_warrior:display_status()
my_warrior:take_damage(30)
my_warrior:shield_bash()
