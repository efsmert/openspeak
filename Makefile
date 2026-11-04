.PHONY: app install run uninstall clean
app:
	scripts/build.sh
install:
	scripts/build.sh --install
run:
	scripts/build.sh --run
uninstall:
	scripts/build.sh --uninstall
clean:
	rm -rf .build build
