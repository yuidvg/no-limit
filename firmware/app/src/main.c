/*
 * M0 bring-up: blink the user LED and print a heartbeat over the UART bridge.
 */
#include <zephyr/kernel.h>
#include <zephyr/drivers/gpio.h>
#include <zephyr/sys/printk.h>

static const struct gpio_dt_spec led = GPIO_DT_SPEC_GET(DT_ALIAS(led0), gpios);

int main(void)
{
	if (!gpio_is_ready_dt(&led) || gpio_pin_configure_dt(&led, GPIO_OUTPUT_INACTIVE) != 0) {
		printk("noli: LED not ready\n");
		return 0;
	}

	for (uint32_t tick = 0;; tick++) {
		gpio_pin_toggle_dt(&led);
		printk("noli: alive %u\n", tick);
		k_msleep(500);
	}
}
