#include <stdio.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdint.h>
#include <amdgpu.h>
#include <amdgpu_drm.h>

static void q(amdgpu_device_handle d, unsigned t, const char *n) {
    int32_t v = -1;
    int r = amdgpu_query_sensor_info(d, t, sizeof(v), &v);
    printf("%-12s rc=%d val=%d\n", n, r, v);
}

int main(void) {
    int fd = open("/dev/dri/card0", O_RDWR);
    if (fd < 0) { perror("open /dev/dri/card0"); return 1; }
    amdgpu_device_handle dev;
    uint32_t maj, min;
    int r = amdgpu_device_initialize(fd, &maj, &min, &dev);
    if (r) { fprintf(stderr, "init rc=%d\n", r); return 2; }
    printf("amdgpu %u.%u\n", maj, min);
    q(dev, AMDGPU_INFO_SENSOR_GPU_TEMP, "temp");
    q(dev, AMDGPU_INFO_SENSOR_GPU_LOAD, "load");
    q(dev, AMDGPU_INFO_SENSOR_GPU_AVG_POWER, "avg_power");
    q(dev, AMDGPU_INFO_SENSOR_GPU_INPUT_POWER, "input_power");
    amdgpu_device_deinitialize(dev);
    close(fd);
    return 0;
}
