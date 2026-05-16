local Loader

function love.load()
    Loader = require("client")
end

function love.update(dt)
    Loader.update(dt)
end

function love.draw()
    Loader.draw()
end

function love.mousepressed(x, y, button, istouch, presses)
    Loader.mousepressed(x, y, button, istouch, presses)
end

function love.mousereleased(x, y, button, istouch, presses)
    Loader.mousereleased(x, y, button, istouch, presses)
end

function love.mousemoved(x, y, dx, dy, istouch)
    Loader.mousemoved(x, y, dx, dy, istouch)
end

function love.wheelmoved(x, y)
    Loader.wheelmoved(x, y)
end

function love.keypressed(key, scancode, isrepeat)
    Loader.keypressed(key, scancode, isrepeat)
end

function love.keyreleased(key, scancode)
    Loader.keyreleased(key, scancode)
end

function love.textinput(text)
    Loader.textinput(text)
end

function love.touchpressed(id, x, y, dx, dy, pressure)
    Loader.touchpressed(id, x, y, dx, dy, pressure)
end

function love.touchreleased(id, x, y, dx, dy, pressure)
    Loader.touchreleased(id, x, y, dx, dy, pressure)
end

function love.touchmoved(id, x, y, dx, dy, pressure)
    Loader.touchmoved(id, x, y, dx, dy, pressure)
end

function love.gamepadpressed(joystick, button)
    Loader.gamepadpressed(joystick, button)
end

function love.gamepadreleased(joystick, button)
    Loader.gamepadreleased(joystick, button)
end

function love.joystickpressed(joystick, button)
    Loader.joystickpressed(joystick, button)
end

function love.joystickreleased(joystick, button)
    Loader.joystickreleased(joystick, button)
end

function love.resize(w, h)
    Loader.resize(w, h)
end

function love.focus(focused)
    Loader.focus(focused)
end

function love.visible(visible)
    Loader.visible(visible)
end

function love.quit()
    if Loader.quit then
        return Loader.quit()
    end
end
