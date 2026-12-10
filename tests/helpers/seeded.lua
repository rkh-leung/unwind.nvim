-- Keep generated cases independent of Neovim's shared math.random state.
return function(seed)
  return function(max)
    seed = (seed * 16807) % 2147483647
    return seed % max + 1
  end
end
