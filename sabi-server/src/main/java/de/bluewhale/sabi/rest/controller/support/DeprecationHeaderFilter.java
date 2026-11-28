/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.rest.controller.support;

import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import org.springframework.core.Ordered;
import org.springframework.stereotype.Component;
import org.springframework.web.filter.OncePerRequestFilter;

import java.io.IOException;

/**
 * Deprecation signalling for the legacy unversioned API routes (FR-043,
 * spec 008-native-ios-client T084 / research R12).
 *
 * <p>Every request to an unversioned {@code /api/…} route (i.e. NOT
 * {@code /api/v1/…}) receives the standard deprecation headers:
 *
 * <ul>
 *   <li>{@code Deprecation: true}</li>
 *   <li>{@code Sunset: Sun, 31 Dec 2027 23:59:59 GMT} — the documented sunset
 *       date (see ADR "Legacy route coexistence"); after it, the unversioned
 *       routes may be removed in a new major version (FR-045).</li>
 * </ul>
 *
 * <p>The legacy routes keep working unchanged until then (FR-042, SC-006) —
 * the headers are advisory and the existing webclient ignores them.
 *
 * <p>Ordered BEFORE the Spring Security chain (order -200 &lt; -100) so that even
 * 401/403 short-circuits by the security filter carry the deprecation signalling.
 */
@Component
public class DeprecationHeaderFilter extends OncePerRequestFilter implements Ordered {

    /** Documented sunset of the unversioned legacy routes (FR-043). */
    static final String SUNSET_DATE = "Sun, 31 Dec 2027 23:59:59 GMT";

    @Override
    public int getOrder() {
        return -200;
    }

    @Override
    protected void doFilterInternal(HttpServletRequest request, HttpServletResponse response, FilterChain filterChain)
            throws ServletException, IOException {
        // getServletPath() excludes the context path (/sabi) — getRequestURI() would
        // never match the "/api/…" prefixes below.
        String path = request.getServletPath();
        if (isLegacyApiPath(path)) {
            response.setHeader("Deprecation", "true");
            response.setHeader("Sunset", SUNSET_DATE);
        }
        filterChain.doFilter(request, response);
    }

    /** Unversioned API routes: {@code /api/…} but NOT the versioned {@code /api/v1/…}. */
    static boolean isLegacyApiPath(String path) {
        return path != null && path.startsWith("/api/") && !path.startsWith("/api/v1/");
    }
}
