.PHONY: help app run install test release bless clean

help:
	@echo "make run                       build and launch ColimaDock.app"
	@echo "make install                   signed build into /Applications, relaunched"
	@echo "make release VERSION=x.y.z     signed + notarized GitHub release on joon-aca (needs a CHANGELOG entry)"
	@echo "make bless VERSION=x.y.z       copy that release and the user guide to beerbellypig/colimadock"
	@echo ""
	@echo "also: make test (debug and release), make app (build only), make clean"

# Release too: the shipped app is a release build, and a release-only miscompile
# once rejected every remote host while the debug tests passed.
test:
	swift test
	swift test -c release -Xswiftc -enable-testing

app: test
	./build-app.sh

run: app
	# SIGTERM quits normally, stopping its SSH tunnels; wait so `open` starts the new build.
	-pkill -x ColimaDock
	@while pgrep -x ColimaDock >/dev/null; do sleep 0.2; done
	open ColimaDock.app

# Signed like a release (minus notarization) so Open at Login behaves as it will for users.
install: app
	Scripts/sign-app.sh
	Scripts/install-app.sh

release: test
	Scripts/release.sh "$(VERSION)"

bless:
	Scripts/bless.sh "$(VERSION)"

clean:
	rm -rf .build ColimaDock.app dist
