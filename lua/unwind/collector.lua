---@module "unwind.collector"
--- File deduplication, frame grouping, and vendor filtering logic.
--- Groups parsed frames by unique file path, maintaining original occurrence order.
--- Delegated to unwind.collector.data.

local data = require('unwind.collector.data')

local M = {}

M.data = data

M.is_vendor_or_ignored = data.is_vendor_or_ignored
M.collect = data.collect

return M
