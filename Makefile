PORTNAME=	gpufan
DISTVERSION=	3.4.0
CATEGORIES=	sysutils

MAINTAINER=	dendem1980@users.noreply.github.com
COMMENT=	GPU fan control daemon for AMD GPUs on FreeBSD
WWW=		https://github.com/dendem1980/gpufan

LICENSE=	BSD2CLAUSE

RUN_DEPENDS=	p5-FFI-Platypus>=0:devel/p5-FFI-Platypus \
		libdrm>0:graphics/libdrm

USES=		perl5 shebangfix
USE_PERL5=	run
SHEBANG_FILES=	gpufan.pl getfan.pl gpuagent.pl
USE_RC_SUBR=	gpufan gpuagent

USE_GITHUB=	yes
GH_ACCOUNT=	dendem1980

NO_BUILD=	yes
NO_ARCH=	yes

SUB_LIST=	PERL=${PERL}

post-patch:
	@${REINPLACE_CMD} -e "s|/usr/local/etc/gpufan.cfg|${PREFIX}/etc/gpufan.cfg|g" \
		${WRKSRC}/gpufan.pl
	@${REINPLACE_CMD} -e "s|/usr/local/lib/libdrm_amdgpu.so.1|${PREFIX}/lib/libdrm_amdgpu.so.1|g" \
		${WRKSRC}/gpuagent.pl

do-install:
	${INSTALL_SCRIPT} ${WRKSRC}/gpufan.pl ${STAGEDIR}${PREFIX}/sbin/gpufan
	${INSTALL_SCRIPT} ${WRKSRC}/getfan.pl ${STAGEDIR}${PREFIX}/sbin/getfan
	${INSTALL_SCRIPT} ${WRKSRC}/gpuagent.pl ${STAGEDIR}${PREFIX}/sbin/gpuagent
	${INSTALL_DATA} ${WRKSRC}/gpufan.cfg.sample ${STAGEDIR}${PREFIX}/etc/gpufan.cfg.sample

.include <bsd.port.mk>
MAKE

