FPC = fpc
FPCFLAGS =

tfc: tfc.pas
	$(FPC) $(FPCFLAGS) tfc.pas

check: tfc
	@sh tests/run.sh

clean:
	rm -f tfc tfc.o

.PHONY: check clean
