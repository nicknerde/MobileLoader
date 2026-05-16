local App = {}

function App:update(dt)
    self.time = (self.time or 0) + dt
end

function App:draw()
    love.graphics.clear(0.08, 0.09, 0.12)
    love.graphics.setColor(1, 1, 1)
    love.graphics.print("Project loaded from server", 40, 40)
    love.graphics.print("Time: " .. string.format("%.2f", self.time or 0), 40, 70)
end

return App
