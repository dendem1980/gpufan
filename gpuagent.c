#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <signal.h>
#include <errno.h>
#include <stdint.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <amdgpu.h>
#include <amdgpu_drm.h>

static volatile sig_atomic_t g_stop = 0;
static void on_sig(int s) { (void)s; g_stop = 1; }

static int qs(amdgpu_device_handle d, unsigned type, int32_t *out) {
    int32_t v = 0;
    int r = amdgpu_query_sensor_info(d, type, sizeof(v), &v);
    if (r != 0) return r;
    *out = v;
    return 0;
}

int main(int argc, char **argv) {
    const char *devpath = "/dev/dri/card0";
    const char *dst = "127.0.0.1";
    int port = 9999;
    int interval_ms = 1000;
    int opt;
    while ((opt = getopt(argc, argv, "d:h:p:i:")) != -1) {
        switch (opt) {
        case 'd': devpath = optarg; break;
        case 'h': dst = optarg; break;
        case 'p': port = atoi(optarg); break;
        case 'i': interval_ms = atoi(optarg); break;
        default:
            fprintf(stderr, "usage: %s [-d /dev/dri/card0] [-h 127.0.0.1] [-p 9999] [-i 1000]\n", argv[0]);
            return 2;
        }
    }
    if (interval_ms < 100) interval_ms = 100;

    signal(SIGTERM, on_sig);
    signal(SIGINT, on_sig);

    int sock = socket(AF_INET, SOCK_DGRAM, 0);
    if (sock < 0) { perror("socket"); return 1; }
    struct sockaddr_in sa;
    memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, dst, &sa.sin_addr) != 1) {
        fprintf(stderr, "bad destination: %s\n", dst);
        return 2;
    }

    int fd = -1;
    amdgpu_device_handle dev = NULL;

    while (!g_stop) {
        if (dev == NULL) {
            fd = open(devpath, O_RDWR);
            if (fd < 0) {
                fprintf(stderr, "open %s: %s\n", devpath, strerror(errno));
                sleep(2);
                continue;
            }
            uint32_t maj, min;
            int r = amdgpu_device_initialize(fd, &maj, &min, &dev);
            if (r != 0) {
                fprintf(stderr, "amdgpu_device_initialize rc=%d\n", r);
                close(fd); fd = -1; dev = NULL;
                sleep(2);
                continue;
            }
            fprintf(stderr, "amdgpu initialized %u.%u\n", maj, min);
        }

        int32_t temp_mc = 0, load = 0, power = 0;
        int rt = qs(dev, AMDGPU_INFO_SENSOR_GPU_TEMP, &temp_mc);
        int rl = qs(dev, AMDGPU_INFO_SENSOR_GPU_LOAD, &load);
        int rp = qs(dev, AMDGPU_INFO_SENSOR_GPU_AVG_POWER, &power);

        char buf[256];
        if (rt == 0 && temp_mc > 0) {
            int temp_c = temp_mc / 1000;
            if (temp_c < 0) temp_c = 0;
            if (temp_c > 150) temp_c = 150;
            if (rl != 0) load = 0;
            if (rp != 0) power = 0;
            if (load < 0) load = 0;
            if (load > 100) load = 100;
            if (power < 0) power = 0;
            snprintf(buf, sizeof(buf),
                     "{\"status\":\"ok\",\"temp\":%d,\"power\":%d,\"load\":%d}",
                     temp_c, (int)power, (int)load);
        } else {
            snprintf(buf, sizeof(buf), "{\"status\":\"error\"}");
            fprintf(stderr, "sensor query failed: temp rc=%d load rc=%d power rc=%d\n",
                    rt, rl, rp);
            amdgpu_device_deinitialize(dev);
            close(fd); fd = -1; dev = NULL;
        }

        if (sendto(sock, buf, strlen(buf), 0, (struct sockaddr *)&sa, sizeof(sa)) < 0)
            fprintf(stderr, "sendto: %s\n", strerror(errno));

        usleep((useconds_t)interval_ms * 1000);
    }

    if (dev) { amdgpu_device_deinitialize(dev); close(fd); }
    close(sock);
    return 0;
}
