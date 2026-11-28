pcall(function() os.setlocale("") end)

local ov = mp.create_osd_overlay("ass-events")
ov.res_x = 1920
ov.res_y = 1080

local function update_clock()
    local time_str = os.date("%I:%M")
    local date_str = os.date("%A, %B %d")
    
    local ass = "{\\an5\\pos(960,370)\\fnSF Pro Display\\fs38\\b1\\c&Hfacfc0&}" .. date_str .. "\n" ..
                "{\\an5\\pos(960,500)\\fnSteelfish Outline\\fs210\\c&Hfacfc0&}" .. time_str
    
    ov.data = ass
    ov:update()
end

mp.add_periodic_timer(1, update_clock)
update_clock()
