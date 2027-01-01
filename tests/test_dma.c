#include <malloc.h>
#include <regsinternal.h>

void test_dma_read_misalign(TestContext *ctx) {
	uint32_t rom = dfs_rom_addr("counter.dat");
	uint8_t rom_copy[4096] __attribute__((aligned(16)));
	uint8_t *ram = memalign(0x1000, 8192);
	DEFER(free(ram));

	data_cache_hit_writeback_invalidate(rom_copy, sizeof(rom_copy));
	dma_read(rom_copy, rom, 4096);

	memset(ram, 0xAA, 8192);
	data_cache_hit_writeback_invalidate(ram, 8192);

	static const uint8_t expAA[16] = { 0xAA,0xAA,0xAA,0xAA,0xAA,0xAA,0xAA,0xAA,0xAA,0xAA,0xAA,0xAA,0xAA,0xAA,0xAA,0xAA, };

	void run(int ram_offset, int rom_offset, int length) {
		dma_read(ram+ram_offset, rom+rom_offset, length);

		ASSERT_EQUAL_MEM(ram+ram_offset-16, expAA, 16, "invalid prefix [%d/%d/%d]", ram_offset, rom_offset, length);
		ASSERT_EQUAL_MEM(ram+ram_offset, rom_copy+rom_offset, length, "invalid data [0x%x/%d/%d]", ram_offset, rom_offset, length);
		ASSERT_EQUAL_MEM(ram+ram_offset+length, expAA, 16, "invalid suffix [0x%x/%d/%d]", ram_offset, rom_offset, length);

		memset(ram+ram_offset, 0xAA, length);
		data_cache_hit_writeback_invalidate(ram+ram_offset, length+1);
	}

	for (int i=0x7e0; i<0x800; i++) {
		for (int j=1;j<224;j++) {
			run(i, i&1, j);
			if (ctx->result == TEST_FAILED)
				return;
		}
	}
}

void test_dma_io_busy(TestContext *ctx) {
	// A CPU write to the PI bus keeps it busy for a while after the store, and
	// no interrupt is raised when it ends. Check that a transfer queued in that
	// window is started anyway.
	// NOTE: some emulators do raise an interrupt there, which hides the problem.
	volatile PI_regs_t *pi = (volatile PI_regs_t *)0xA4600000;
	uint8_t buf[16] __attribute__((aligned(16)));
	uint32_t rom = dfs_rom_addr("counter.dat");
	uint32_t word = io_read(rom);

	data_cache_hit_writeback_invalidate(buf, sizeof(buf));

	// Use the slowest bus timings. With the normal ones, the window is so short
	// that the code often misses it.
	uint32_t latency = pi->dom1_latency, pulse_width = pi->dom1_pulse_width;
	DEFER(dma_wait(); pi->dom1_latency = latency; pi->dom1_pulse_width = pulse_width);
	dma_wait();
	pi->dom1_latency = 0xFF;
	pi->dom1_pulse_width = 0xFF;

	// Always write back the same value, in case the cart has a writable ROM.
	io_write(rom, word);
	if (!(*PI_STATUS & PI_STATUS_IO_BUSY))
		SKIP("PI busy time after a CPU write is not emulated");

	for (int i=0; i<64; i++) {
		io_write(rom, word);
		uint64_t ticket = dma_read_raw_async(buf, rom, sizeof(buf));

		uint32_t start = TICKS_READ();
		while (!dma_finished(ticket) && TICKS_SINCE(start) < TICKS_FROM_MS(10)) {}

		if (!dma_finished(ticket)) {
			// Queue another transfer now that the bus is idle. This gets the
			// queue going again, so that the next tests can run.
			dma_read_raw_async(buf, rom, sizeof(buf));
			dma_wait();
			ASSERT(false, "transfer never started [%d]", i);
		}
	}
}
