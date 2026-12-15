module github.com/cosgroveb/clanky

go 1.27.5

require github.com/clnkr-ai/clnkr v0.0.0

require (
	golang.org/x/mobile v0.0.0-20261210021432-8278c22f72ca // indirect
	golang.org/x/mod v0.44.0 // indirect
	golang.org/x/sync v0.25.0 // indirect
	golang.org/x/tools v0.54.0 // indirect
)

replace github.com/clnkr-ai/clnkr => ./build/deps/clnkr

tool golang.org/x/mobile/cmd/gobind
