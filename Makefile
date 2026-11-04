.PHONY: app install run clean
app:
	scripts/build.sh
install:
	scripts/build.sh --install --run
run:
	scripts/build.sh --run
clean:
	rm -rf .build build
